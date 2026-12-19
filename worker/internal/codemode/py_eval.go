package codemode

import (
	"errors"
	"fmt"
	"math"
	"strings"
)

var (
	errBreak    = errors.New("break")
	errContinue = errors.New("continue")
)

type returnSignal struct{ v *value }

func (r *returnSignal) Error() string { return "return" }

type env struct {
	vars   map[string]*value
	parent *env
	exc    *pyExc
}

func (e *env) get(name string) (*value, bool) {
	for e != nil {
		if v, ok := e.vars[name]; ok {
			return v, true
		}
		e = e.parent
	}
	return nil, false
}

func (e *env) set(name string, v *value) {
	if e.vars == nil {
		e.vars = map[string]*value{}
	}
	e.vars[name] = v
}

type host struct {
	call func(name string, args map[string]any) (map[string]any, error)
	mem  func(op, key, rawJSON string) (string, bool, error)
	log  func(string)
}

func evalProgram(body []stmt, h host) (*value, error) {
	e := newGlobal(h)
	_, err := evalBlock(body, e)
	if r, ok := err.(*returnSignal); ok {
		if r.v == nil {
			return none, nil
		}
		if r.v.k == vCoro {
			return nil, py("RuntimeError", "coroutine was never awaited")
		}
		return r.v, nil
	}
	if errors.Is(err, errBreak) {
		return nil, py("SyntaxError", "'break' outside loop")
	}
	if errors.Is(err, errContinue) {
		return nil, py("SyntaxError", "'continue' outside loop")
	}
	if err != nil {
		return nil, err
	}
	return none, nil
}

func evalBlock(body []stmt, e *env) (*value, error) {
	var last *value
	for _, s := range body {
		v, err := evalStmt(s, e)
		if err != nil {
			return nil, err
		}
		if v != nil {
			last = v
		}
	}
	return last, nil
}

func evalBlockErr(body []stmt, e *env) error {
	_, err := evalBlock(body, e)
	return err
}

func evalStmt(s stmt, e *env) (*value, error) {
	switch st := s.(type) {
	case *passStmt:
		return nil, nil
	case *breakStmt:
		return nil, errBreak
	case *contStmt:
		return nil, errContinue
	case *exprStmt:
		return evalExpr(st.value, e)
	case *returnStmt:
		if st.value == nil {
			return nil, &returnSignal{none}
		}
		v, err := evalExpr(st.value, e)
		if err != nil {
			return nil, err
		}
		return nil, &returnSignal{v}
	case *raiseStmt:
		if st.value == nil {
			if e.exc == nil {
				return nil, py("RuntimeError", "No active exception to reraise")
			}
			return nil, e.exc
		}
		v, err := evalExpr(st.value, e)
		if err != nil {
			return nil, err
		}
		if v.k == vExc && v.exc != nil {
			return nil, v.exc
		}
		if v.k == vExcType {
			return nil, &pyExc{typ: v.s}
		}
		return nil, py("TypeError", "exceptions must derive from BaseException")
	case *assertStmt:
		cond, err := evalExpr(st.test, e)
		if err != nil {
			return nil, err
		}
		if !cond.truth() {
			msg := ""
			if st.msg != nil {
				mv, err := evalExpr(st.msg, e)
				if err != nil {
					return nil, err
				}
				msg = mv.String()
			}
			return nil, py("AssertionError", msg)
		}
		return nil, nil
	case *assignStmt:
		val, err := evalExpr(st.value, e)
		if err != nil {
			return nil, err
		}
		for _, target := range st.targets {
			if err := assign(target, val, e); err != nil {
				return nil, err
			}
		}
		return nil, nil
	case *augStmt:
		cur, err := evalExpr(st.target, e)
		if err != nil {
			return nil, err
		}
		rhs, err := evalExpr(st.value, e)
		if err != nil {
			return nil, err
		}
		if st.op == "+=" && cur.k == vList && rhs.k == vList {
			cur.list = append(cur.list, rhs.list...)
			return nil, nil
		}
		next, err := binOp(st.op[:len(st.op)-1], cur, rhs)
		if err != nil {
			return nil, err
		}
		return nil, assign(st.target, next, e)
	case *ifStmt:
		for _, cl := range st.clauses {
			cond, err := evalExpr(cl.test, e)
			if err != nil {
				return nil, err
			}
			if cond.truth() {
				return evalBlock(cl.body, e)
			}
		}
		return evalBlock(st.orelse, e)
	case *whileStmt:
		for {
			cond, err := evalExpr(st.test, e)
			if err != nil {
				return nil, err
			}
			if !cond.truth() {
				break
			}
			err = evalBlockErr(st.body, e)
			if errors.Is(err, errBreak) {
				return nil, nil
			}
			if errors.Is(err, errContinue) {
				continue
			}
			if err != nil {
				return nil, err
			}
		}
		return evalBlock(st.orelse, e)
	case *forStmt:
		iterVal, err := evalExpr(st.iter, e)
		if err != nil {
			return nil, err
		}
		it, err := iterate(iterVal)
		if err != nil {
			return nil, err
		}
		broke := false
		for {
			item, ok, err := it()
			if err != nil {
				return nil, err
			}
			if !ok {
				break
			}
			if err := assign(st.target, item, e); err != nil {
				return nil, err
			}
			err = evalBlockErr(st.body, e)
			if errors.Is(err, errBreak) {
				broke = true
				break
			}
			if errors.Is(err, errContinue) {
				continue
			}
			if err != nil {
				return nil, err
			}
		}
		if !broke {
			return evalBlock(st.orelse, e)
		}
		return nil, nil
	case *tryStmt:
		return nil, evalTry(st, e)
	case *funcStmt:
		return nil, defineFunc(st, e)
	case *seqStmt:
		return evalBlock(st.body, e)
	default:
		return nil, fmt.Errorf("unknown statement")
	}
}

func evalTry(st *tryStmt, e *env) error {
	err := evalBlockErr(st.body, e)
	if pe, ok := err.(*pyExc); ok {
		handled := false
		for _, h := range st.handlers {
			if matchHandler(pe, h, e) {
				if h.name != "" {
					e.set(h.name, &value{k: vExc, exc: pe, s: pe.typ})
				}
				e.exc = pe
				err = evalBlockErr(h.body, e)
				handled = true
				break
			}
		}
		if !handled {
			// err stays the original exception
		}
	} else if err == nil {
		err = evalBlockErr(st.orelse, e)
	}
	if len(st.final) > 0 {
		if ferr := evalBlockErr(st.final, e); ferr != nil {
			return ferr
		}
	}
	return err
}

func matchHandler(pe *pyExc, h handler, e *env) bool {
	if h.typ == nil {
		return true
	}
	typ, err := evalExpr(h.typ, e)
	if err != nil {
		return false
	}
	ok, _ := isinstance(&value{k: vExc, exc: pe, s: pe.typ}, typ)
	return ok
}

func defineFunc(st *funcStmt, e *env) error {
	uf := &userFunc{name: st.name, body: st.body, env: e, async: st.async}
	for _, p := range st.params {
		bp := boundParam{name: p.name}
		if p.def != nil {
			v, err := evalExpr(p.def, e)
			if err != nil {
				return err
			}
			bp.def = v
			bp.hasDef = true
		}
		uf.params = append(uf.params, bp)
	}
	e.set(st.name, &value{k: vFunc, fn: uf, s: st.name})
	return nil
}

func evalExpr(ex expr, e *env) (*value, error) {
	switch x := ex.(type) {
	case *litExpr:
		return x.v, nil
	case *nameExpr:
		if v, ok := e.get(x.id); ok {
			return v, nil
		}
		return nil, py("NameError", "name '"+x.id+"' is not defined")
	case *unaryExpr:
		v, err := evalExpr(x.x, e)
		if err != nil {
			return nil, err
		}
		return unaryOp(x.op, v)
	case *binExpr:
		l, err := evalExpr(x.l, e)
		if err != nil {
			return nil, err
		}
		r, err := evalExpr(x.r, e)
		if err != nil {
			return nil, err
		}
		return binOp(x.op, l, r)
	case *boolExpr:
		l, err := evalExpr(x.l, e)
		if err != nil {
			return nil, err
		}
		if x.op == "or" && l.truth() {
			return l, nil
		}
		if x.op == "and" && !l.truth() {
			return l, nil
		}
		return evalExpr(x.r, e)
	case *cmpExpr:
		left, err := evalExpr(x.left, e)
		if err != nil {
			return nil, err
		}
		for i, op := range x.ops {
			right, err := evalExpr(x.rest[i], e)
			if err != nil {
				return nil, err
			}
			ok, err := cmpOp(op, left, right)
			if err != nil || !ok {
				return boolVal(ok), err
			}
			left = right
		}
		return vTrue, nil
	case *callExpr:
		fn, err := evalExpr(x.fn, e)
		if err != nil {
			return nil, err
		}
		args := make([]*value, len(x.args))
		for i, a := range x.args {
			v, err := evalExpr(a, e)
			if err != nil {
				return nil, err
			}
			args[i] = v
		}
		kw := map[string]*value{}
		for _, k := range x.kwargs {
			v, err := evalExpr(k.value, e)
			if err != nil {
				return nil, err
			}
			kw[k.name] = v
		}
		return callVal(fn, args, kw)
	case *attrExpr:
		obj, err := evalExpr(x.x, e)
		if err != nil {
			return nil, err
		}
		return getAttr(obj, x.name)
	case *indexExpr:
		obj, err := evalExpr(x.x, e)
		if err != nil {
			return nil, err
		}
		key, err := evalExpr(x.index, e)
		if err != nil {
			return nil, err
		}
		return getitem(obj, key)
	case *sliceExpr:
		return evalSlice(x, e)
	case *listExpr:
		items, err := evalList(x.elts, e)
		if err != nil {
			return nil, err
		}
		return listVal(items), nil
	case *tupleExpr:
		items, err := evalList(x.elts, e)
		if err != nil {
			return nil, err
		}
		return tupleVal(items), nil
	case *dictExpr:
		d := newDict()
		for i := range x.keys {
			k, err := evalExpr(x.keys[i], e)
			if err != nil {
				return nil, err
			}
			v, err := evalExpr(x.vals[i], e)
			if err != nil {
				return nil, err
			}
			d.set(k, v)
		}
		return &value{k: vDict, dict: d}, nil
	case *setExpr:
		s := newSet()
		for _, el := range x.elts {
			v, err := evalExpr(el, e)
			if err != nil {
				return nil, err
			}
			s.add(v)
		}
		return &value{k: vSet, set: s}, nil
	case *compExpr:
		return evalComp(x, e)
	case *ifExpr:
		cond, err := evalExpr(x.test, e)
		if err != nil {
			return nil, err
		}
		if cond.truth() {
			return evalExpr(x.body, e)
		}
		return evalExpr(x.orelse, e)
	case *lambdaExpr:
		uf := &userFunc{name: "<lambda>", exprBody: x.body, env: e}
		for _, p := range x.params {
			bp := boundParam{name: p.name}
			if p.def != nil {
				v, err := evalExpr(p.def, e)
				if err != nil {
					return nil, err
				}
				bp.def = v
				bp.hasDef = true
			}
			uf.params = append(uf.params, bp)
		}
		return &value{k: vFunc, fn: uf, s: "<lambda>"}, nil
	case *fstringExpr:
		return evalF(x, e)
	case *awaitExpr:
		v, err := evalExpr(x.x, e)
		if err != nil {
			return nil, err
		}
		if v.k != vCoro || v.coro == nil {
			return nil, py("TypeError", "object can't be awaited")
		}
		return v.coro()
	default:
		return nil, fmt.Errorf("unknown expression")
	}
}

func evalList(elts []expr, e *env) ([]*value, error) {
	out := make([]*value, len(elts))
	for i, el := range elts {
		v, err := evalExpr(el, e)
		if err != nil {
			return nil, err
		}
		out[i] = v
	}
	return out, nil
}

func evalSlice(x *sliceExpr, e *env) (*value, error) {
	sl := &sliceObj{}
	var err error
	if x.start != nil {
		sl.start, err = evalExpr(x.start, e)
		if err != nil {
			return nil, err
		}
	}
	if x.stop != nil {
		sl.stop, err = evalExpr(x.stop, e)
		if err != nil {
			return nil, err
		}
	}
	if x.step != nil {
		sl.step, err = evalExpr(x.step, e)
		if err != nil {
			return nil, err
		}
	}
	return &value{k: vSlice, sl: sl}, nil
}

func evalF(x *fstringExpr, e *env) (*value, error) {
	var b strings.Builder
	for _, part := range x.parts {
		if part.expr == nil {
			b.WriteString(part.lit)
			continue
		}
		v, err := evalExpr(part.expr, e)
		if err != nil {
			return nil, err
		}
		text := v.String()
		if part.conv == "r" || part.conv == "a" {
			text = v.Repr()
		}
		if part.spec != "" {
			text = applySpec(v, part.spec, text)
		}
		b.WriteString(text)
	}
	return strVal(b.String()), nil
}

func applySpec(v *value, spec, fallback string) string {
	if strings.HasPrefix(spec, ".") && strings.HasSuffix(spec, "f") {
		n, err := parseInt(spec[1 : len(spec)-1])
		if err == nil && isNum(v) {
			f, _ := num(v)
			return fmt.Sprintf("%.*f", n, f)
		}
	}
	return fallback
}

func parseInt(s string) (int, error) {
	n, err := fmt.Sscan(s)
	_ = n
	var v int
	_, err = fmt.Sscanf(s, "%d", &v)
	return v, err
}

func evalComp(c *compExpr, e *env) (*value, error) {
	list := []*value{}
	set := newSet()
	dict := newDict()
	var err error
	var walk func(i int, en *env) error
	walk = func(i int, en *env) error {
		if i == len(c.gens) {
			elt, err := evalExpr(c.elt, en)
			if err != nil {
				return err
			}
			switch c.kind {
			case "dict":
				key, err := evalExpr(c.key, en)
				if err != nil {
					return err
				}
				dict.set(key, elt)
			case "set":
				set.add(elt)
			default:
				list = append(list, elt)
			}
			return nil
		}
		g := c.gens[i]
		iterVal, err := evalExpr(g.iter, en)
		if err != nil {
			return err
		}
		it, err := iterate(iterVal)
		if err != nil {
			return err
		}
		for {
			item, ok, err := it()
			if err != nil {
				return err
			}
			if !ok {
				return nil
			}
			child := &env{vars: map[string]*value{}, parent: en}
			if err := assign(g.target, item, child); err != nil {
				return err
			}
			okIf := true
			for _, cond := range g.ifs {
				cv, err := evalExpr(cond, child)
				if err != nil {
					return err
				}
				if !cv.truth() {
					okIf = false
					break
				}
			}
			if !okIf {
				continue
			}
			if err := walk(i+1, child); err != nil {
				return err
			}
		}
	}
	err = walk(0, e)
	if err != nil {
		return nil, err
	}
	switch c.kind {
	case "dict":
		return &value{k: vDict, dict: dict}, nil
	case "set":
		return &value{k: vSet, set: set}, nil
	case "gen":
		items := list
		i := 0
		return &value{k: vIter, iter: func() (*value, bool, error) {
			if i >= len(items) {
				return nil, false, nil
			}
			v := items[i]
			i++
			return v, true, nil
		}}, nil
	default:
		return listVal(list), nil
	}
}

func assign(target expr, val *value, e *env) error {
	switch t := target.(type) {
	case *nameExpr:
		if t.id == "True" || t.id == "False" || t.id == "None" {
			return py("SyntaxError", "cannot assign to "+t.id)
		}
		e.set(t.id, val)
		return nil
	case *tupleExpr:
		return unpack(t.elts, val, e)
	case *listExpr:
		return unpack(t.elts, val, e)
	case *indexExpr:
		obj, err := evalExpr(t.x, e)
		if err != nil {
			return err
		}
		key, err := evalExpr(t.index, e)
		if err != nil {
			return err
		}
		return setitem(obj, key, val)
	default:
		return py("SyntaxError", "cannot assign to expression")
	}
}

func unpack(elts []expr, val *value, e *env) error {
	seq, err := collect(val)
	if err != nil {
		return err
	}
	if len(seq) < len(elts) {
		return py("ValueError", "not enough values to unpack")
	}
	if len(seq) > len(elts) {
		return py("ValueError", "too many values to unpack")
	}
	for i, el := range elts {
		if err := assign(el, seq[i], e); err != nil {
			return err
		}
	}
	return nil
}

func callVal(fn *value, args []*value, kw map[string]*value) (*value, error) {
	if fn == nil {
		return nil, py("TypeError", "object is not callable")
	}
	switch fn.k {
	case vBuiltin:
		if fn.builtin == nil {
			return nil, py("TypeError", "object is not callable")
		}
		return fn.builtin(args, kw)
	case vMethod:
		return fn.method(args, kw)
	case vFunc:
		if fn.fn != nil && fn.fn.async {
			f := fn
			a := append([]*value{}, args...)
			m := map[string]*value{}
			for k, v := range kw {
				m[k] = v
			}
			return &value{k: vCoro, coro: func() (*value, error) { return callUser(f, a, m) }}, nil
		}
		return callUser(fn, args, kw)
	case vExcType:
		msg := ""
		if len(args) > 0 {
			msg = args[0].String()
		}
		return &value{k: vExc, exc: &pyExc{fn.s, msg}, s: fn.s}, nil
	default:
		return nil, py("TypeError", "'"+typeName(fn)+"' object is not callable")
	}
}

func callUser(fn *value, args []*value, kw map[string]*value) (*value, error) {
	f := fn.fn
	child := &env{vars: map[string]*value{}, parent: f.env}
	if len(args) > len(f.params) {
		return nil, py("TypeError", "too many positional arguments")
	}
	for i, p := range f.params {
		if i < len(args) {
			if _, ok := kw[p.name]; ok {
				return nil, py("TypeError", "multiple values for argument '"+p.name+"'")
			}
			child.set(p.name, args[i])
			continue
		}
		if v, ok := kw[p.name]; ok {
			child.set(p.name, v)
			delete(kw, p.name)
			continue
		}
		if p.hasDef {
			child.set(p.name, p.def)
			continue
		}
		return nil, py("TypeError", "missing a required argument: '"+p.name+"'")
	}
	if len(kw) > 0 {
		for name := range kw {
			return nil, py("TypeError", "got an unexpected keyword argument '"+name+"'")
		}
	}
	if f.exprBody != nil {
		return evalExpr(f.exprBody, child)
	}
	_, err := evalBlock(f.body, child)
	if r, ok := err.(*returnSignal); ok {
		if r.v == nil {
			return none, nil
		}
		return r.v, nil
	}
	if err != nil {
		return nil, err
	}
	return none, nil
}

func unaryOp(op string, v *value) (*value, error) {
	switch op {
	case "not":
		return boolVal(!v.truth()), nil
	case "+":
		if !isNum(v) {
			return nil, py("TypeError", "bad operand type for unary +")
		}
		if v.k == vFloat {
			return v, nil
		}
		n, _ := asInt(v)
		return intVal(n), nil
	case "-":
		if v.k == vFloat {
			return floatVal(-v.f), nil
		}
		if v.k == vInt || v.k == vBool {
			n, _ := asInt(v)
			return intVal(-n), nil
		}
		return nil, py("TypeError", "bad operand type for unary -")
	case "~":
		n, ok := asInt(v)
		if !ok {
			return nil, py("TypeError", "bad operand type for unary ~")
		}
		return intVal(^n), nil
	default:
		return nil, py("TypeError", "unknown unary "+op)
	}
}

func binOp(op string, l, r *value) (*value, error) {
	switch op {
	case "+":
		return addValues(l, r)
	case "-":
		return numOp(l, r, func(a, b float64) float64 { return a - b }, func(a, b int64) int64 { return a - b }, false)
	case "*":
		return mulValues(l, r)
	case "/":
		return trueDiv(l, r)
	case "//":
		return floorDiv(l, r)
	case "%":
		return modOp(l, r)
	case "**":
		return powOp(l, r, nil)
	case "&", "|", "^", "<<", ">>":
		return bitOp(op, l, r)
	default:
		return nil, py("TypeError", "unsupported operator "+op)
	}
}

func addValues(l, r *value) (*value, error) {
	if l.k == vStr && r.k == vStr {
		return strVal(l.s + r.s), nil
	}
	if l.k == vList && r.k == vList {
		out := append([]*value{}, l.list...)
		out = append(out, r.list...)
		return listVal(out), nil
	}
	if l.k == vTuple && r.k == vTuple {
		out := append([]*value{}, l.list...)
		out = append(out, r.list...)
		return tupleVal(out), nil
	}
	return numOp(l, r, func(a, b float64) float64 { return a + b }, func(a, b int64) int64 { return a + b }, false)
}

func mulValues(l, r *value) (*value, error) {
	if (l.k == vStr && isNum(r)) || (r.k == vStr && isNum(l)) {
		s, n := l, r
		if r.k == vStr {
			s, n = r, l
		}
		count, ok := asInt(n)
		if !ok {
			return nil, py("TypeError", "can't multiply sequence by non-int")
		}
		if count < 0 {
			count = 0
		}
		if count > 1000000 {
			return nil, py("OverflowError", "result too large")
		}
		return strVal(strings.Repeat(s.s, int(count))), nil
	}
	if (l.k == vList && isNum(r)) || (r.k == vList && isNum(l)) {
		seq, n := l, r
		if r.k == vList {
			seq, n = r, l
		}
		count, ok := asInt(n)
		if !ok || (n.k == vFloat) {
			return nil, py("TypeError", "can't multiply sequence by non-int")
		}
		if count < 0 {
			count = 0
		}
		if int(count)*len(seq.list) > 1000000 {
			return nil, py("OverflowError", "result too large")
		}
		out := []*value{}
		for i := int64(0); i < count; i++ {
			out = append(out, seq.list...)
		}
		return listVal(out), nil
	}
	return numOp(l, r, func(a, b float64) float64 { return a * b }, func(a, b int64) int64 { return a * b }, false)
}

func numOp(l, r *value, ff func(float64, float64) float64, ii func(int64, int64) int64, forceFloat bool) (*value, error) {
	if !isNum(l) || !isNum(r) {
		return nil, py("TypeError", "unsupported operand type(s)")
	}
	lf, lfloat := num(l)
	rf, rfloat := num(r)
	if forceFloat || lfloat || rfloat || l.k == vFloat || r.k == vFloat {
		return floatVal(ff(lf, rf)), nil
	}
	li, _ := asInt(l)
	ri, _ := asInt(r)
	return intVal(ii(li, ri)), nil
}

func trueDiv(l, r *value) (*value, error) {
	if !isNum(l) || !isNum(r) {
		return nil, py("TypeError", "unsupported operand type(s) for /")
	}
	lf, _ := num(l)
	rf, _ := num(r)
	if rf == 0 {
		return nil, py("ZeroDivisionError", "division by zero")
	}
	return floatVal(lf / rf), nil
}

func floorDiv(l, r *value) (*value, error) {
	if !isNum(l) || !isNum(r) {
		return nil, py("TypeError", "unsupported operand type(s) for //")
	}
	if (l.k == vFloat || r.k == vFloat) && l.k != vBool && r.k != vBool {
		lf, _ := num(l)
		rf, _ := num(r)
		if rf == 0 {
			return nil, py("ZeroDivisionError", "float division by zero")
		}
		return floatVal(math.Floor(lf / rf)), nil
	}
	li, _ := asInt(l)
	ri, _ := asInt(r)
	if ri == 0 {
		return nil, py("ZeroDivisionError", "integer division or modulo by zero")
	}
	return intVal(pyFloorDiv(li, ri)), nil
}

func pyFloorDiv(a, b int64) int64 {
	q := a / b
	r := a % b
	if r != 0 && (a < 0) != (b < 0) {
		q--
	}
	return q
}

func pyMod(a, b int64) int64 {
	r := a % b
	if r != 0 && (a < 0) != (b < 0) {
		r += b
	}
	return r
}

func modOp(l, r *value) (*value, error) {
	if l.k == vStr {
		return nil, py("TypeError", "not all arguments converted during string formatting")
	}
	if !isNum(l) || !isNum(r) {
		return nil, py("TypeError", "unsupported operand type(s) for %")
	}
	if l.k == vFloat || r.k == vFloat {
		lf, _ := num(l)
		rf, _ := num(r)
		if rf == 0 {
			return nil, py("ZeroDivisionError", "float modulo")
		}
		return floatVal(math.Mod(math.Mod(lf, rf)+rf, rf)), nil
	}
	li, _ := asInt(l)
	ri, _ := asInt(r)
	if ri == 0 {
		return nil, py("ZeroDivisionError", "integer division or modulo by zero")
	}
	return intVal(pyMod(li, ri)), nil
}

func powOp(l, r, mod *value) (*value, error) {
	if mod != nil {
		li, ok1 := asInt(l)
		ei, ok2 := asInt(r)
		mi, ok3 := asInt(mod)
		if !ok1 || !ok2 || !ok3 {
			return nil, py("TypeError", "pow() 3rd argument not allowed unless all arguments are integers")
		}
		if mi == 0 {
			return nil, py("ValueError", "pow() 3rd argument cannot be 0")
		}
		if ei < 0 {
			return nil, py("ValueError", "pow() negative exponent with mod")
		}
		return intVal(modPow(li, ei, mi)), nil
	}
	if !isNum(l) || !isNum(r) {
		return nil, py("TypeError", "unsupported operand type(s) for **")
	}
	ri, riOK := asInt(r)
	if l.k != vFloat && r.k != vFloat && riOK && ri >= 0 {
		li, _ := asInt(l)
		acc := int64(1)
		base := li
		exp := ri
		for exp > 0 {
			if exp&1 == 1 {
				if willMulOverflow(acc, base) {
					return floatVal(math.Pow(float64(li), float64(ri))), nil
				}
				acc *= base
			}
			exp >>= 1
			if exp > 0 {
				if willMulOverflow(base, base) {
					return floatVal(math.Pow(float64(li), float64(ri))), nil
				}
				base *= base
			}
		}
		return intVal(acc), nil
	}
	lf, _ := num(l)
	rf, _ := num(r)
	return floatVal(math.Pow(lf, rf)), nil
}

func willMulOverflow(a, b int64) bool {
	if a == 0 || b == 0 {
		return false
	}
	if a == math.MinInt64 || b == math.MinInt64 {
		return true
	}
	if a < 0 {
		a = -a
	}
	if b < 0 {
		b = -b
	}
	return a > math.MaxInt64/b
}

func modPow(base, exp, mod int64) int64 {
	if mod < 0 {
		mod = -mod
	}
	result := int64(1)
	b := base % mod
	if b < 0 {
		b += mod
	}
	for exp > 0 {
		if exp&1 == 1 {
			result = (result * b) % mod
		}
		b = (b * b) % mod
		exp >>= 1
	}
	return result
}

func bitOp(op string, l, r *value) (*value, error) {
	li, ok1 := asInt(l)
	ri, ok2 := asInt(r)
	if !ok1 || !ok2 || l.k == vFloat || r.k == vFloat {
		return nil, py("TypeError", "unsupported operand type(s) for "+op)
	}
	switch op {
	case "&":
		return intVal(li & ri), nil
	case "|":
		return intVal(li | ri), nil
	case "^":
		return intVal(li ^ ri), nil
	case "<<":
		if ri < 0 {
			return nil, py("ValueError", "negative shift count")
		}
		return intVal(li << uint64(ri)), nil
	case ">>":
		if ri < 0 {
			return nil, py("ValueError", "negative shift count")
		}
		return intVal(li >> uint64(ri)), nil
	default:
		return nil, py("TypeError", op)
	}
}

func cmpOp(op string, l, r *value) (bool, error) {
	switch op {
	case "==":
		return equal(l, r), nil
	case "!=":
		return !equal(l, r), nil
	case "is":
		return isSame(l, r), nil
	case "is not":
		return !isSame(l, r), nil
	case "in":
		return contains(r, l)
	case "not in":
		ok, err := contains(r, l)
		return !ok, err
	default:
		c, err := compare(l, r)
		if err != nil {
			return false, err
		}
		switch op {
		case "<":
			return c < 0, nil
		case ">":
			return c > 0, nil
		case "<=":
			return c <= 0, nil
		case ">=":
			return c >= 0, nil
		default:
			return false, py("TypeError", op)
		}
	}
}

func isSame(a, b *value) bool {
	if a == b {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	if a.k == vNone && b.k == vNone {
		return true
	}
	if a.k == vBool && b.k == vBool {
		return a.b == b.b
	}
	return false
}

func contains(container, item *value) (bool, error) {
	switch container.k {
	case vStr:
		if item.k != vStr {
			return false, py("TypeError", "'in <string>' requires string as left operand")
		}
		return strings.Contains(container.s, item.s), nil
	case vList, vTuple:
		for _, el := range container.list {
			if equal(el, item) {
				return true, nil
			}
		}
		return false, nil
	case vDict:
		_, ok := container.dict.get(item)
		return ok, nil
	case vSet:
		return container.set.has(item), nil
	case vRange:
		n, ok := asInt(item)
		if !ok {
			return false, nil
		}
		r := container.rng
		if r.step > 0 {
			if n < r.start || n >= r.stop {
				return false, nil
			}
			return (n-r.start)%r.step == 0, nil
		}
		if n > r.start || n <= r.stop {
			return false, nil
		}
		return (r.start-n)%(-r.step) == 0, nil
	default:
		return false, py("TypeError", "argument of type '"+typeName(container)+"' is not iterable")
	}
}

func iterate(v *value) (func() (*value, bool, error), error) {
	if v == nil {
		return nil, py("TypeError", "object is not iterable")
	}
	switch v.k {
	case vList, vTuple:
		items := v.list
		i := 0
		return func() (*value, bool, error) {
			if i >= len(items) {
				return nil, false, nil
			}
			item := items[i]
			i++
			return item, true, nil
		}, nil
	case vStr:
		rs := []rune(v.s)
		i := 0
		return func() (*value, bool, error) {
			if i >= len(rs) {
				return nil, false, nil
			}
			s := string(rs[i])
			i++
			return strVal(s), true, nil
		}, nil
	case vDict:
		pairs := v.dict.pairs
		i := 0
		return func() (*value, bool, error) {
			if i >= len(pairs) {
				return nil, false, nil
			}
			k := pairs[i].k
			i++
			return k, true, nil
		}, nil
	case vSet:
		order := append([]string{}, v.set.order...)
		vals := v.set.vals
		i := 0
		return func() (*value, bool, error) {
			if i >= len(order) {
				return nil, false, nil
			}
			item := vals[order[i]]
			i++
			return item, true, nil
		}, nil
	case vRange:
		r := v.rng
		i := r.start
		return func() (*value, bool, error) {
			if r.step > 0 && i >= r.stop {
				return nil, false, nil
			}
			if r.step < 0 && i <= r.stop {
				return nil, false, nil
			}
			cur := i
			i += r.step
			return intVal(cur), true, nil
		}, nil
	case vIter:
		if v.iter == nil {
			return nil, py("TypeError", "object is not iterable")
		}
		return v.iter, nil
	default:
		return nil, py("TypeError", "'"+typeName(v)+"' object is not iterable")
	}
}

func collect(v *value) ([]*value, error) {
	it, err := iterate(v)
	if err != nil {
		return nil, err
	}
	var out []*value
	for {
		item, ok, err := it()
		if err != nil {
			return nil, err
		}
		if !ok {
			return out, nil
		}
		out = append(out, item)
		if len(out) > 2000000 {
			return nil, py("OverflowError", "too many items")
		}
	}
}

func getitem(obj, key *value) (*value, error) {
	if key != nil && key.k == vSlice {
		return getslice(obj, key.sl)
	}
	switch obj.k {
	case vList, vTuple:
		n, ok := asInt(key)
		if !ok {
			return nil, py("TypeError", "indices must be integers")
		}
		i, ok := normIndex(len(obj.list), int(n))
		if !ok {
			return nil, py("IndexError", typeName(obj)+" index out of range")
		}
		return obj.list[i], nil
	case vStr:
		rs := []rune(obj.s)
		n, ok := asInt(key)
		if !ok {
			return nil, py("TypeError", "string indices must be integers")
		}
		i, ok := normIndex(len(rs), int(n))
		if !ok {
			return nil, py("IndexError", "string index out of range")
		}
		return strVal(string(rs[i])), nil
	case vDict:
		got, ok := obj.dict.get(key)
		if !ok {
			return nil, py("KeyError", key.Repr())
		}
		return got, nil
	case vRange:
		n, ok := asInt(key)
		if !ok {
			return nil, py("TypeError", "range indices must be integers")
		}
		length := rangeLen(obj.rng)
		i, ok := normIndex(int(length), int(n))
		if !ok {
			return nil, py("IndexError", "range object index out of range")
		}
		return intVal(obj.rng.start + int64(i)*obj.rng.step), nil
	default:
		return nil, py("TypeError", "'"+typeName(obj)+"' object is not subscriptable")
	}
}

func setitem(obj, key, val *value) error {
	if key != nil && key.k == vSlice {
		return setslice(obj, key.sl, val)
	}
	switch obj.k {
	case vList:
		n, ok := asInt(key)
		if !ok {
			return py("TypeError", "list indices must be integers")
		}
		i, ok := normIndex(len(obj.list), int(n))
		if !ok {
			return py("IndexError", "list assignment index out of range")
		}
		obj.list[i] = val
		return nil
	case vDict:
		obj.dict.set(key, val)
		return nil
	default:
		return py("TypeError", "'"+typeName(obj)+"' object does not support item assignment")
	}
}

func normIndex(n, i int) (int, bool) {
	if i < 0 {
		i += n
	}
	if i < 0 || i >= n {
		return 0, false
	}
	return i, true
}

func getslice(obj *value, sl *sliceObj) (*value, error) {
	switch obj.k {
	case vList, vTuple:
		idx, err := sliceIndexes(len(obj.list), sl)
		if err != nil {
			return nil, err
		}
		out := make([]*value, len(idx))
		for i, at := range idx {
			out[i] = obj.list[at]
		}
		if obj.k == vTuple {
			return tupleVal(out), nil
		}
		return listVal(out), nil
	case vStr:
		rs := []rune(obj.s)
		idx, err := sliceIndexes(len(rs), sl)
		if err != nil {
			return nil, err
		}
		chars := make([]rune, len(idx))
		for i, at := range idx {
			chars[i] = rs[at]
		}
		return strVal(string(chars)), nil
	default:
		return nil, py("TypeError", "'"+typeName(obj)+"' object is not subscriptable")
	}
}

func setslice(obj *value, sl *sliceObj, val *value) error {
	if obj.k != vList {
		return py("TypeError", "slice assignment requires a list")
	}
	rhs, err := collect(val)
	if err != nil {
		return err
	}
	idx, err := sliceIndexes(len(obj.list), sl)
	if err != nil {
		return err
	}
	step := 1
	if sl.step != nil {
		n, ok := asInt(sl.step)
		if !ok {
			return py("TypeError", "slice indices must be integers")
		}
		step = int(n)
	}
	if step != 1 && len(idx) != len(rhs) {
		return py("ValueError", "attempt to assign sequence of size mismatch")
	}
	if step == 1 {
		start, end := 0, 0
		if len(idx) > 0 {
			start = idx[0]
			end = idx[len(idx)-1] + 1
		} else {
			start = emptySlicePoint(len(obj.list), sl)
			end = start
		}
		out := append([]*value{}, obj.list[:start]...)
		out = append(out, rhs...)
		out = append(out, obj.list[end:]...)
		obj.list = out
		return nil
	}
	for i, at := range idx {
		obj.list[at] = rhs[i]
	}
	return nil
}

func emptySlicePoint(n int, sl *sliceObj) int {
	start := 0
	if sl.start != nil {
		if v, ok := asInt(sl.start); ok {
			start = int(v)
			if start < 0 {
				start += n
			}
		}
	}
	if start < 0 {
		start = 0
	}
	if start > n {
		start = n
	}
	return start
}

func sliceIndexes(length int, sl *sliceObj) ([]int, error) {
	step := 1
	if sl.step != nil {
		n, ok := asInt(sl.step)
		if !ok {
			return nil, py("TypeError", "slice indices must be integers")
		}
		step = int(n)
		if step == 0 {
			return nil, py("ValueError", "slice step cannot be zero")
		}
	}
	var start, stop int
	if sl.start == nil {
		if step > 0 {
			start = 0
		} else {
			start = length - 1
		}
	} else {
		n, ok := asInt(sl.start)
		if !ok {
			return nil, py("TypeError", "slice indices must be integers")
		}
		start = adjustBound(int(n), length, step > 0, true)
	}
	if sl.stop == nil {
		if step > 0 {
			stop = length
		} else {
			stop = -1
		}
	} else {
		n, ok := asInt(sl.stop)
		if !ok {
			return nil, py("TypeError", "slice indices must be integers")
		}
		stop = adjustBound(int(n), length, step > 0, false)
	}
	var idx []int
	if step > 0 {
		for i := start; i < stop; i += step {
			idx = append(idx, i)
		}
	} else {
		for i := start; i > stop; i += step {
			idx = append(idx, i)
		}
	}
	return idx, nil
}

func adjustBound(v, length int, positive, isStart bool) int {
	if v < 0 {
		v += length
	}
	if positive {
		if v < 0 {
			return 0
		}
		if v > length {
			return length
		}
		return v
	}
	if v < 0 {
		return -1
	}
	if v >= length {
		if isStart {
			return length - 1
		}
		return length
	}
	return v
}

func rangeLen(r rangeObj) int64 {
	if r.step > 0 {
		if r.start >= r.stop {
			return 0
		}
		return (r.stop - r.start + r.step - 1) / r.step
	}
	if r.start <= r.stop {
		return 0
	}
	step := -r.step
	return (r.start - r.stop + step - 1) / step
}

func getAttr(v *value, name string) (*value, error) {
	if strings.HasPrefix(name, "_") {
		return nil, py("AttributeError", "access to private attribute '"+name+"' is not allowed in execute")
	}
	if v != nil && v.attr != nil {
		return v.attr(name)
	}
	switch v.k {
	case vStr:
		return strMethod(v, name)
	case vList:
		return listMethod(v, name)
	case vDict:
		return dictMethod(v, name)
	case vSet:
		return setMethod(v, name)
	case vMatch:
		return matchMethod(v, name)
	case vPat:
		return patMethod(v, name)
	case vExc:
		if name == "args" {
			msg := ""
			if v.exc != nil {
				msg = v.exc.msg
			}
			return tupleVal([]*value{strVal(msg)}), nil
		}
	}
	return nil, py("AttributeError", "'"+typeName(v)+"' object has no attribute '"+name+"'")
}

func methodVal(name string, fn func(args []*value, kw map[string]*value) (*value, error)) *value {
	return &value{k: vMethod, s: name, method: fn}
}

func isinstance(obj, cls *value) (bool, error) {
	if cls == nil {
		return false, py("TypeError", "isinstance() arg 2 must be a type")
	}
	if cls.k == vTuple || cls.k == vList {
		for _, c := range cls.list {
			ok, err := isinstance(obj, c)
			if err != nil {
				return false, err
			}
			if ok {
				return true, nil
			}
		}
		return false, nil
	}
	if cls.k == vExcType {
		if obj != nil && obj.k == vExc && obj.exc != nil {
			return isExcSub(obj.exc.typ, cls.s), nil
		}
		return false, nil
	}
	if cls.typeTag != "" {
		if cls.typeTag == "int" && obj != nil && obj.k == vBool {
			return true, nil
		}
		return typeName(obj) == cls.typeTag, nil
	}
	return false, py("TypeError", "isinstance() arg 2 must be a type")
}

func isExcSub(typ, want string) bool {
	if typ == want {
		return true
	}
	if typ != "Exception" && want == "Exception" {
		return true
	}
	return false
}
