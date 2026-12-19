package codemode

import (
	"encoding/json"
	"fmt"
	"math"
	"strconv"
	"strings"
	"unicode/utf8"
)

type vkind int

const (
	vNone vkind = iota
	vBool
	vInt
	vFloat
	vStr
	vList
	vTuple
	vDict
	vSet
	vFunc
	vBuiltin
	vExcType
	vExc
	vRange
	vSlice
	vIter
	vCoro
	vModule
	vMethod
	vPat
	vMatch
)

type value struct {
	k        vkind
	b        bool
	i        int64
	f        float64
	s        string
	list     []*value
	dict     *dictObj
	set      *setObj
	fn       *userFunc
	builtin  func(args []*value, kw map[string]*value) (*value, error)
	method   func(args []*value, kw map[string]*value) (*value, error)
	rng      rangeObj
	sl       *sliceObj
	iter     func() (*value, bool, error)
	coro     func() (*value, error)
	coroSafe bool
	attr     func(name string) (*value, error)
	exc      *pyExc
	groups   []string
	spans    [][2]int
	frozen   bool
	typeTag  string
}

type dictObj struct{ pairs []pair }
type pair struct{ k, v *value }
type setObj struct {
	order []string
	vals  map[string]*value
}
type rangeObj struct{ start, stop, step int64 }
type sliceObj struct{ start, stop, step *value }
type userFunc struct {
	name     string
	params   []boundParam
	body     []stmt
	exprBody expr
	env      *env
	async    bool
}
type boundParam struct {
	name   string
	def    *value
	hasDef bool
}
type pyExc struct {
	typ string
	msg string
}

func (e *pyExc) Error() string {
	if e.msg == "" {
		return e.typ
	}
	return e.msg
}

func py(typ, msg string) *pyExc { return &pyExc{typ, msg} }

var (
	none   = &value{k: vNone}
	vTrue  = &value{k: vBool, b: true}
	vFalse = &value{k: vBool, b: false}
)

func boolVal(b bool) *value {
	if b {
		return vTrue
	}
	return vFalse
}
func intVal(n int64) *value          { return &value{k: vInt, i: n} }
func floatVal(f float64) *value      { return &value{k: vFloat, f: f} }
func strVal(s string) *value         { return &value{k: vStr, s: s} }
func listVal(items []*value) *value  { return &value{k: vList, list: items} }
func tupleVal(items []*value) *value { return &value{k: vTuple, list: items} }

func newDict() *dictObj { return &dictObj{} }

func (d *dictObj) set(k, v *value) {
	key := dictKey(k)
	for i := range d.pairs {
		if dictKey(d.pairs[i].k) == key {
			d.pairs[i].v = v
			return
		}
	}
	d.pairs = append(d.pairs, pair{k, v})
}

func (d *dictObj) get(k *value) (*value, bool) {
	key := dictKey(k)
	for _, p := range d.pairs {
		if dictKey(p.k) == key {
			return p.v, true
		}
	}
	return nil, false
}

func (d *dictObj) del(k *value) bool {
	key := dictKey(k)
	for i, p := range d.pairs {
		if dictKey(p.k) == key {
			d.pairs = append(d.pairs[:i], d.pairs[i+1:]...)
			return true
		}
	}
	return false
}

func newSet() *setObj { return &setObj{vals: map[string]*value{}} }

func (s *setObj) add(v *value) {
	key := dictKey(v)
	if _, ok := s.vals[key]; ok {
		return
	}
	s.vals[key] = v
	s.order = append(s.order, key)
}

func (s *setObj) has(v *value) bool {
	_, ok := s.vals[dictKey(v)]
	return ok
}

func dictKey(k *value) string {
	switch k.k {
	case vBool:
		if k.b {
			return "i:1"
		}
		return "i:0"
	case vInt:
		return "i:" + strconv.FormatInt(k.i, 10)
	case vFloat:
		if !math.IsInf(k.f, 0) && !math.IsNaN(k.f) && k.f == math.Trunc(k.f) && k.f < 9e18 && k.f > -9e18 {
			return "i:" + strconv.FormatInt(int64(k.f), 10)
		}
		return "f:" + strconv.FormatFloat(k.f, 'g', -1, 64)
	case vStr:
		return "s:" + k.s
	case vNone:
		return "n"
	case vTuple:
		b := "t:"
		for _, el := range k.list {
			b += dictKey(el) + ","
		}
		return b
	default:
		return "r:" + k.Repr()
	}
}

func (v *value) truth() bool {
	if v == nil {
		return false
	}
	switch v.k {
	case vNone:
		return false
	case vBool:
		return v.b
	case vInt:
		return v.i != 0
	case vFloat:
		return v.f != 0 && !math.IsNaN(v.f)
	case vStr:
		return v.s != ""
	case vList, vTuple:
		return len(v.list) > 0
	case vDict:
		return v.dict != nil && len(v.dict.pairs) > 0
	case vSet:
		return v.set != nil && len(v.set.order) > 0
	default:
		return true
	}
}

func (v *value) String() string {
	if v == nil || v.k == vNone {
		return "None"
	}
	switch v.k {
	case vBool:
		if v.b {
			return "True"
		}
		return "False"
	case vInt:
		return strconv.FormatInt(v.i, 10)
	case vFloat:
		return formatFloat(v.f)
	case vStr:
		return v.s
	case vExc:
		if v.exc == nil || v.exc.msg == "" {
			return ""
		}
		return v.exc.msg
	default:
		return v.Repr()
	}
}

func (v *value) Repr() string {
	if v == nil || v.k == vNone {
		return "None"
	}
	switch v.k {
	case vBool:
		return v.String()
	case vInt:
		return v.String()
	case vFloat:
		return formatFloat(v.f)
	case vStr:
		return quotePy(v.s)
	case vList:
		return seqRepr("[", "]", v.list, false)
	case vTuple:
		return seqRepr("(", ")", v.list, true)
	case vDict:
		if v.dict == nil || len(v.dict.pairs) == 0 {
			return "{}"
		}
		parts := make([]string, len(v.dict.pairs))
		for i, p := range v.dict.pairs {
			parts[i] = p.k.Repr() + ": " + p.v.Repr()
		}
		return "{" + strings.Join(parts, ", ") + "}"
	case vSet:
		if v.set == nil || len(v.set.order) == 0 {
			if v.frozen {
				return "frozenset()"
			}
			return "set()"
		}
		parts := make([]string, 0, len(v.set.order))
		for _, key := range v.set.order {
			parts = append(parts, v.set.vals[key].Repr())
		}
		body := "{" + strings.Join(parts, ", ") + "}"
		if v.frozen {
			return "frozenset(" + body + ")"
		}
		return body
	case vRange:
		if v.rng.step == 1 {
			return fmt.Sprintf("range(%d, %d)", v.rng.start, v.rng.stop)
		}
		return fmt.Sprintf("range(%d, %d, %d)", v.rng.start, v.rng.stop, v.rng.step)
	case vFunc:
		name := v.s
		if v.fn != nil && v.fn.name != "" {
			name = v.fn.name
		}
		return "<function " + name + ">"
	case vBuiltin, vMethod:
		if v.s != "" {
			return "<built-in function " + v.s + ">"
		}
		return "<built-in function>"
	case vExcType:
		return "<class '" + v.s + "'>"
	case vExc:
		if v.exc == nil {
			return "Exception()"
		}
		return v.exc.typ + "(" + quotePy(v.exc.msg) + ")"
	case vModule:
		return "<module '" + v.s + "'>"
	case vCoro:
		return "<coroutine>"
	case vIter:
		return "<iterator>"
	case vMatch:
		return "<re.Match object>"
	case vPat:
		return "re.compile(" + quotePy(v.s) + ")"
	default:
		return "<object>"
	}
}

func seqRepr(open, close string, items []*value, tuple bool) string {
	if len(items) == 0 {
		if tuple {
			return "()"
		}
		return open + close
	}
	parts := make([]string, len(items))
	for i, item := range items {
		parts[i] = item.Repr()
	}
	if tuple && len(items) == 1 {
		return "(" + parts[0] + ",)"
	}
	return open + strings.Join(parts, ", ") + close
}

func quotePy(s string) string {
	quote := byte('\'')
	if strings.Contains(s, "'") && !strings.Contains(s, "\"") {
		quote = '"'
	}
	var b strings.Builder
	b.WriteByte(quote)
	for _, r := range s {
		switch r {
		case '\\':
			b.WriteString(`\\`)
		case '\n':
			b.WriteString(`\n`)
		case '\r':
			b.WriteString(`\r`)
		case '\t':
			b.WriteString(`\t`)
		case rune(quote):
			b.WriteByte('\\')
			b.WriteRune(r)
		default:
			if r < 32 || r == 0x7f {
				fmt.Fprintf(&b, `\x%02x`, r)
			} else {
				b.WriteRune(r)
			}
		}
	}
	b.WriteByte(quote)
	return b.String()
}

func formatFloat(f float64) string {
	if math.IsNaN(f) {
		return "nan"
	}
	if math.IsInf(f, 1) {
		return "inf"
	}
	if math.IsInf(f, -1) {
		return "-inf"
	}
	s := strconv.FormatFloat(f, 'g', -1, 64)
	if !strings.ContainsAny(s, ".eE") {
		s += ".0"
	}
	return s
}

func typeName(v *value) string {
	if v == nil {
		return "NoneType"
	}
	switch v.k {
	case vNone:
		return "NoneType"
	case vBool:
		return "bool"
	case vInt:
		return "int"
	case vFloat:
		return "float"
	case vStr:
		return "str"
	case vList:
		return "list"
	case vTuple:
		return "tuple"
	case vDict:
		return "dict"
	case vSet:
		if v.frozen {
			return "frozenset"
		}
		return "set"
	case vFunc:
		return "function"
	case vRange:
		return "range"
	case vExc:
		if v.exc != nil {
			return v.exc.typ
		}
		return "Exception"
	case vModule:
		return "module"
	default:
		return "object"
	}
}

func (v *value) goValue() any {
	if v == nil || v.k == vNone {
		return nil
	}
	switch v.k {
	case vBool:
		return v.b
	case vInt:
		if v.i >= math.MinInt && v.i <= math.MaxInt {
			return int(v.i)
		}
		return v.i
	case vFloat:
		return v.f
	case vStr:
		return v.s
	case vList, vTuple:
		out := make([]any, len(v.list))
		for i, item := range v.list {
			out[i] = item.goValue()
		}
		return out
	case vDict:
		return v.goMap()
	default:
		return v.String()
	}
}

func (v *value) goMap() map[string]any {
	m := map[string]any{}
	if v == nil || v.dict == nil {
		return m
	}
	for _, p := range v.dict.pairs {
		key := p.k.String()
		if p.k.k == vStr {
			key = p.k.s
		}
		m[key] = p.v.goValue()
	}
	return m
}

func isNum(v *value) bool {
	return v != nil && (v.k == vInt || v.k == vFloat || v.k == vBool)
}

func num(v *value) (float64, bool) {
	switch v.k {
	case vBool:
		if v.b {
			return 1, false
		}
		return 0, false
	case vInt:
		return float64(v.i), false
	case vFloat:
		return v.f, true
	default:
		return 0, false
	}
}

func asInt(v *value) (int64, bool) {
	switch v.k {
	case vBool:
		if v.b {
			return 1, true
		}
		return 0, true
	case vInt:
		return v.i, true
	case vFloat:
		if math.IsNaN(v.f) || math.IsInf(v.f, 0) {
			return 0, false
		}
		return int64(v.f), true
	default:
		return 0, false
	}
}

func equal(a, b *value) bool {
	if a == b {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	if isNum(a) && isNum(b) {
		af, _ := num(a)
		bf, _ := num(b)
		return af == bf
	}
	if a.k != b.k {
		return false
	}
	switch a.k {
	case vNone:
		return true
	case vStr:
		return a.s == b.s
	case vList, vTuple:
		if len(a.list) != len(b.list) {
			return false
		}
		for i := range a.list {
			if !equal(a.list[i], b.list[i]) {
				return false
			}
		}
		return true
	case vDict:
		if len(a.dict.pairs) != len(b.dict.pairs) {
			return false
		}
		for _, p := range a.dict.pairs {
			got, ok := b.dict.get(p.k)
			if !ok || !equal(got, p.v) {
				return false
			}
		}
		return true
	case vSet:
		if len(a.set.order) != len(b.set.order) {
			return false
		}
		for _, key := range a.set.order {
			if !b.set.has(a.set.vals[key]) {
				return false
			}
		}
		return true
	default:
		return false
	}
}

func compare(a, b *value) (int, error) {
	if isNum(a) && isNum(b) {
		af, _ := num(a)
		bf, _ := num(b)
		switch {
		case af < bf:
			return -1, nil
		case af > bf:
			return 1, nil
		default:
			return 0, nil
		}
	}
	if a.k == vStr && b.k == vStr {
		return strings.Compare(a.s, b.s), nil
	}
	if (a.k == vList || a.k == vTuple) && a.k == b.k {
		n := len(a.list)
		if len(b.list) < n {
			n = len(b.list)
		}
		for i := 0; i < n; i++ {
			c, err := compare(a.list[i], b.list[i])
			if err != nil || c != 0 {
				return c, err
			}
		}
		switch {
		case len(a.list) < len(b.list):
			return -1, nil
		case len(a.list) > len(b.list):
			return 1, nil
		default:
			return 0, nil
		}
	}
	return 0, py("TypeError", "comparison not supported between '"+typeName(a)+"' and '"+typeName(b)+"'")
}

func dumpJSON(v *value) (string, error) {
	var b strings.Builder
	if err := writeJSON(&b, v); err != nil {
		return "", err
	}
	return b.String(), nil
}

func writeJSON(b *strings.Builder, v *value) error {
	if v == nil || v.k == vNone {
		b.WriteString("null")
		return nil
	}
	switch v.k {
	case vBool:
		if v.b {
			b.WriteString("true")
		} else {
			b.WriteString("false")
		}
	case vInt:
		b.WriteString(strconv.FormatInt(v.i, 10))
	case vFloat:
		if math.IsNaN(v.f) || math.IsInf(v.f, 0) {
			return py("ValueError", "Out of range float values are not JSON compliant")
		}
		b.WriteString(formatFloat(v.f))
	case vStr:
		b.WriteString(jsonQuote(v.s))
	case vList, vTuple:
		b.WriteByte('[')
		for i, item := range v.list {
			if i > 0 {
				b.WriteString(", ")
			}
			if err := writeJSON(b, item); err != nil {
				return err
			}
		}
		b.WriteByte(']')
	case vDict:
		b.WriteByte('{')
		for i, p := range v.dict.pairs {
			if p.k.k != vStr {
				return py("TypeError", "keys must be str, not "+typeName(p.k))
			}
			if i > 0 {
				b.WriteString(", ")
			}
			b.WriteString(jsonQuote(p.k.s))
			b.WriteString(": ")
			if err := writeJSON(b, p.v); err != nil {
				return err
			}
		}
		b.WriteByte('}')
	default:
		return py("TypeError", typeName(v)+" is not JSON serializable")
	}
	return nil
}

func jsonQuote(s string) string {
	var b strings.Builder
	b.WriteByte('"')
	for _, r := range s {
		switch r {
		case '"':
			b.WriteString(`\"`)
		case '\\':
			b.WriteString(`\\`)
		case '\b':
			b.WriteString(`\b`)
		case '\f':
			b.WriteString(`\f`)
		case '\n':
			b.WriteString(`\n`)
		case '\r':
			b.WriteString(`\r`)
		case '\t':
			b.WriteString(`\t`)
		default:
			if r < 0x20 || r > 0x7e {
				fmt.Fprintf(&b, `\u%04x`, r)
			} else {
				b.WriteRune(r)
			}
		}
	}
	b.WriteByte('"')
	return b.String()
}

func loadJSON(s string) (*value, error) {
	dec := json.NewDecoder(strings.NewReader(s))
	dec.UseNumber()
	v, err := readJSON(dec)
	if err != nil {
		return nil, py("ValueError", "Expecting value")
	}
	return v, nil
}

func readJSON(dec *json.Decoder) (*value, error) {
	tok, err := dec.Token()
	if err != nil {
		return nil, err
	}
	switch t := tok.(type) {
	case json.Delim:
		if t == '{' {
			d := newDict()
			for dec.More() {
				keyTok, err := dec.Token()
				if err != nil {
					return nil, err
				}
				key, _ := keyTok.(string)
				val, err := readJSON(dec)
				if err != nil {
					return nil, err
				}
				d.set(strVal(key), val)
			}
			if _, err := dec.Token(); err != nil {
				return nil, err
			}
			return &value{k: vDict, dict: d}, nil
		}
		if t == '[' {
			var items []*value
			for dec.More() {
				item, err := readJSON(dec)
				if err != nil {
					return nil, err
				}
				items = append(items, item)
			}
			if _, err := dec.Token(); err != nil {
				return nil, err
			}
			return listVal(items), nil
		}
		return nil, fmt.Errorf("bad json")
	case string:
		return strVal(t), nil
	case bool:
		return boolVal(t), nil
	case nil:
		return none, nil
	case json.Number:
		if i, err := t.Int64(); err == nil {
			return intVal(i), nil
		}
		f, err := t.Float64()
		if err != nil {
			return nil, err
		}
		return floatVal(f), nil
	default:
		return nil, fmt.Errorf("bad json")
	}
}

func fromGo(v any) *value {
	switch t := v.(type) {
	case nil:
		return none
	case bool:
		return boolVal(t)
	case string:
		return strVal(t)
	case int:
		return intVal(int64(t))
	case int64:
		return intVal(t)
	case float64:
		if !math.IsInf(t, 0) && t == math.Trunc(t) && t < 9223372036854775808.0 && t >= -9223372036854775808.0 {
			return intVal(int64(t))
		}
		return floatVal(t)
	case json.Number:
		if i, err := t.Int64(); err == nil {
			return intVal(i)
		}
		f, _ := t.Float64()
		return floatVal(f)
	case map[string]any:
		d := newDict()
		for k, item := range t {
			d.set(strVal(k), fromGo(item))
		}
		return &value{k: vDict, dict: d}
	case []any:
		items := make([]*value, len(t))
		for i, item := range t {
			items[i] = fromGo(item)
		}
		return listVal(items)
	default:
		return strVal(fmt.Sprint(t))
	}
}

func runeLen(s string) int { return utf8.RuneCountInString(s) }
