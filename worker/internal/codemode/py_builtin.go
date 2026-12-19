package codemode

import (
	"encoding/json"
	"math"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"
)

func newGlobal(h host) *env {
	e := &env{vars: map[string]*value{}}
	e.set("True", vTrue)
	e.set("False", vFalse)
	e.set("None", none)
	for _, name := range []string{
		"Exception", "ValueError", "TypeError", "KeyError", "IndexError",
		"RuntimeError", "AssertionError", "ZeroDivisionError", "StopIteration",
	} {
		e.set(name, &value{k: vExcType, s: name})
	}
	plain := map[string]func([]*value, map[string]*value) (*value, error){
		"abs": bAbs, "all": bAll, "any": bAny, "bool": bBool, "chr": bChr,
		"dict": bDict, "divmod": bDivmod, "enumerate": bEnumerate, "filter": bFilter,
		"float": bFloat, "frozenset": bFrozen, "int": bInt, "isinstance": bIsinstance,
		"len": bLen, "list": bList, "map": bMap, "max": bMax, "min": bMin, "ord": bOrd,
		"pow": bPow, "range": bRange, "repr": bRepr, "reversed": bReversed, "round": bRound,
		"set": bSet, "slice": bSlice, "sorted": bSorted, "str": bStr, "sum": bSum,
		"tuple": bTuple, "zip": bZip,
	}
	for name, fn := range plain {
		tag := ""
		switch name {
		case "int", "str", "bool", "float", "list", "dict", "set", "tuple", "frozenset":
			tag = name
		}
		e.set(name, &value{k: vBuiltin, s: name, builtin: fn, typeTag: tag})
	}
	e.set("print", &value{k: vBuiltin, s: "print", builtin: bPrint(h.log)})
	e.set("sleep", &value{k: vBuiltin, s: "sleep", builtin: bSleep})
	e.set("gather", &value{k: vBuiltin, s: "gather", builtin: bGather})
	e.set("json", jsonModule())
	e.set("re", reModule())
	e.set("mem", memModule(h.mem))
	e.set("tools", toolsModule(h.call))
	return e
}

func need(args []*value, n int, name string) error {
	if len(args) < n {
		return py("TypeError", name+" expected at least "+strconv.Itoa(n)+" arguments")
	}
	return nil
}

func bAbs(args []*value, _ map[string]*value) (*value, error) {
	if err := need(args, 1, "abs"); err != nil {
		return nil, err
	}
	if args[0].k == vFloat {
		return floatVal(math.Abs(args[0].f)), nil
	}
	n, ok := asInt(args[0])
	if !ok {
		return nil, py("TypeError", "bad operand type for abs()")
	}
	if n < 0 {
		n = -n
	}
	return intVal(n), nil
}

func bAll(args []*value, _ map[string]*value) (*value, error) {
	if err := need(args, 1, "all"); err != nil {
		return nil, err
	}
	it, err := iterate(args[0])
	if err != nil {
		return nil, err
	}
	for {
		item, ok, err := it()
		if err != nil {
			return nil, err
		}
		if !ok {
			return vTrue, nil
		}
		if !item.truth() {
			return vFalse, nil
		}
	}
}

func bAny(args []*value, _ map[string]*value) (*value, error) {
	if err := need(args, 1, "any"); err != nil {
		return nil, err
	}
	it, err := iterate(args[0])
	if err != nil {
		return nil, err
	}
	for {
		item, ok, err := it()
		if err != nil {
			return nil, err
		}
		if !ok {
			return vFalse, nil
		}
		if item.truth() {
			return vTrue, nil
		}
	}
}

func bBool(args []*value, _ map[string]*value) (*value, error) {
	if len(args) == 0 {
		return vFalse, nil
	}
	return boolVal(args[0].truth()), nil
}

func bChr(args []*value, _ map[string]*value) (*value, error) {
	if err := need(args, 1, "chr"); err != nil {
		return nil, err
	}
	n, ok := asInt(args[0])
	if !ok {
		return nil, py("TypeError", "an integer is required")
	}
	if n < 0 || n > unicode.MaxRune {
		return nil, py("ValueError", "chr() arg not in range(0x110000)")
	}
	return strVal(string(rune(n))), nil
}

func bDict(args []*value, kw map[string]*value) (*value, error) {
	d := newDict()
	if len(args) > 1 {
		return nil, py("TypeError", "dict expected at most 1 argument")
	}
	if len(args) == 1 {
		if args[0].k == vDict {
			for _, p := range args[0].dict.pairs {
				d.set(p.k, p.v)
			}
		} else {
			it, err := iterate(args[0])
			if err != nil {
				return nil, err
			}
			for {
				item, ok, err := it()
				if err != nil {
					return nil, err
				}
				if !ok {
					break
				}
				seq, err := collect(item)
				if err != nil || len(seq) != 2 {
					return nil, py("ValueError", "dictionary update sequence element has length mismatch")
				}
				d.set(seq[0], seq[1])
			}
		}
	}
	for name, v := range kw {
		d.set(strVal(name), v)
	}
	return &value{k: vDict, dict: d}, nil
}

func bDivmod(args []*value, _ map[string]*value) (*value, error) {
	if err := need(args, 2, "divmod"); err != nil {
		return nil, err
	}
	q, err := floorDiv(args[0], args[1])
	if err != nil {
		return nil, err
	}
	r, err := modOp(args[0], args[1])
	if err != nil {
		return nil, err
	}
	return tupleVal([]*value{q, r}), nil
}

func bEnumerate(args []*value, _ map[string]*value) (*value, error) {
	if err := need(args, 1, "enumerate"); err != nil {
		return nil, err
	}
	it, err := iterate(args[0])
	if err != nil {
		return nil, err
	}
	i := int64(0)
	if len(args) > 1 {
		n, ok := asInt(args[1])
		if !ok {
			return nil, py("TypeError", "enumerate start must be an integer")
		}
		i = n
	}
	return &value{k: vIter, iter: func() (*value, bool, error) {
		item, ok, err := it()
		if err != nil || !ok {
			return item, ok, err
		}
		pair := tupleVal([]*value{intVal(i), item})
		i++
		return pair, true, nil
	}}, nil
}

func bFilter(args []*value, _ map[string]*value) (*value, error) {
	if err := need(args, 2, "filter"); err != nil {
		return nil, err
	}
	fn := args[0]
	it, err := iterate(args[1])
	if err != nil {
		return nil, err
	}
	return &value{k: vIter, iter: func() (*value, bool, error) {
		for {
			item, ok, err := it()
			if err != nil || !ok {
				return nil, ok, err
			}
			var keep *value
			if fn == nil || fn.k == vNone {
				keep = item
			} else {
				keep, err = callVal(fn, []*value{item}, nil)
				if err != nil {
					return nil, false, err
				}
			}
			if keep.truth() {
				return item, true, nil
			}
		}
	}}, nil
}

func bFloat(args []*value, _ map[string]*value) (*value, error) {
	if len(args) == 0 {
		return floatVal(0), nil
	}
	v := args[0]
	switch v.k {
	case vFloat:
		return v, nil
	case vInt, vBool:
		f, _ := num(v)
		return floatVal(f), nil
	case vStr:
		f, err := strconv.ParseFloat(strings.TrimSpace(v.s), 64)
		if err != nil {
			return nil, py("ValueError", "could not convert string to float")
		}
		return floatVal(f), nil
	default:
		return nil, py("TypeError", "float() argument must be a string or a real number")
	}
}

func bFrozen(args []*value, kw map[string]*value) (*value, error) {
	v, err := bSet(args, kw)
	if err != nil {
		return nil, err
	}
	v.frozen = true
	return v, nil
}

func bInt(args []*value, _ map[string]*value) (*value, error) {
	if len(args) == 0 {
		return intVal(0), nil
	}
	base := 10
	if len(args) > 1 && args[1].k != vNone {
		n, ok := asInt(args[1])
		if !ok {
			return nil, py("TypeError", "int() base must be an integer")
		}
		base = int(n)
	}
	v := args[0]
	switch v.k {
	case vInt:
		return v, nil
	case vBool:
		n, _ := asInt(v)
		return intVal(n), nil
	case vFloat:
		return intVal(int64(v.f)), nil
	case vStr:
		s := strings.TrimSpace(v.s)
		n, err := strconv.ParseInt(s, base, 64)
		if err != nil {
			return nil, py("ValueError", "invalid literal for int() with base "+strconv.Itoa(base)+": "+quotePy(s))
		}
		return intVal(n), nil
	default:
		return nil, py("TypeError", "int() argument must be a string or a number")
	}
}

func bIsinstance(args []*value, _ map[string]*value) (*value, error) {
	if err := need(args, 2, "isinstance"); err != nil {
		return nil, err
	}
	ok, err := isinstance(args[0], args[1])
	if err != nil {
		return nil, err
	}
	return boolVal(ok), nil
}

func bLen(args []*value, _ map[string]*value) (*value, error) {
	if err := need(args, 1, "len"); err != nil {
		return nil, err
	}
	v := args[0]
	switch v.k {
	case vStr:
		return intVal(int64(utf8.RuneCountInString(v.s))), nil
	case vList, vTuple:
		return intVal(int64(len(v.list))), nil
	case vDict:
		return intVal(int64(len(v.dict.pairs))), nil
	case vSet:
		return intVal(int64(len(v.set.order))), nil
	case vRange:
		return intVal(rangeLen(v.rng)), nil
	default:
		return nil, py("TypeError", "object of type '"+typeName(v)+"' has no len()")
	}
}

func bList(args []*value, _ map[string]*value) (*value, error) {
	if len(args) == 0 {
		return listVal(nil), nil
	}
	items, err := collect(args[0])
	if err != nil {
		return nil, err
	}
	return listVal(items), nil
}

func bTuple(args []*value, _ map[string]*value) (*value, error) {
	if len(args) == 0 {
		return tupleVal(nil), nil
	}
	items, err := collect(args[0])
	if err != nil {
		return nil, err
	}
	return tupleVal(items), nil
}

func bSet(args []*value, _ map[string]*value) (*value, error) {
	s := newSet()
	if len(args) == 0 {
		return &value{k: vSet, set: s}, nil
	}
	items, err := collect(args[0])
	if err != nil {
		return nil, err
	}
	for _, item := range items {
		s.add(item)
	}
	return &value{k: vSet, set: s}, nil
}

func bMap(args []*value, _ map[string]*value) (*value, error) {
	if len(args) < 2 {
		return nil, py("TypeError", "map expected at least 2 arguments")
	}
	fn := args[0]
	its := make([]func() (*value, bool, error), len(args)-1)
	for i, a := range args[1:] {
		it, err := iterate(a)
		if err != nil {
			return nil, err
		}
		its[i] = it
	}
	return &value{k: vIter, iter: func() (*value, bool, error) {
		callArgs := make([]*value, len(its))
		for i, it := range its {
			item, ok, err := it()
			if err != nil || !ok {
				return nil, ok, err
			}
			callArgs[i] = item
		}
		got, err := callVal(fn, callArgs, nil)
		if err != nil {
			return nil, false, err
		}
		return got, true, nil
	}}, nil
}

func bMax(args []*value, kw map[string]*value) (*value, error) {
	return minMax(true, args, kw)
}
func bMin(args []*value, kw map[string]*value) (*value, error) {
	return minMax(false, args, kw)
}

func minMax(wantMax bool, args []*value, kw map[string]*value) (*value, error) {
	name := "min"
	if wantMax {
		name = "max"
	}
	if len(args) == 0 {
		return nil, py("TypeError", name+" expected at least 1 argument")
	}
	var items []*value
	if len(args) == 1 {
		seq, err := collect(args[0])
		if err != nil {
			return nil, err
		}
		items = seq
	} else {
		items = args
	}
	if len(items) == 0 {
		if d, ok := kw["default"]; ok {
			return d, nil
		}
		return nil, py("ValueError", name+"() iterable argument is empty")
	}
	var keyf *value
	if k, ok := kw["key"]; ok && k.k != vNone {
		keyf = k
	}
	best := items[0]
	bestKey := best
	if keyf != nil {
		v, err := callVal(keyf, []*value{best}, nil)
		if err != nil {
			return nil, err
		}
		bestKey = v
	}
	for _, item := range items[1:] {
		curKey := item
		if keyf != nil {
			v, err := callVal(keyf, []*value{item}, nil)
			if err != nil {
				return nil, err
			}
			curKey = v
		}
		cmp, err := compare(curKey, bestKey)
		if err != nil {
			return nil, err
		}
		if (wantMax && cmp > 0) || (!wantMax && cmp < 0) {
			best = item
			bestKey = curKey
		}
	}
	return best, nil
}

func bOrd(args []*value, _ map[string]*value) (*value, error) {
	if err := need(args, 1, "ord"); err != nil {
		return nil, err
	}
	if args[0].k != vStr {
		return nil, py("TypeError", "ord() expected string of length 1")
	}
	rs := []rune(args[0].s)
	if len(rs) != 1 {
		return nil, py("TypeError", "ord() expected a character")
	}
	return intVal(int64(rs[0])), nil
}

func bPow(args []*value, _ map[string]*value) (*value, error) {
	if len(args) < 2 || len(args) > 3 {
		return nil, py("TypeError", "pow expected 2 or 3 arguments")
	}
	var mod *value
	if len(args) == 3 {
		mod = args[2]
	}
	return powOp(args[0], args[1], mod)
}

func bRange(args []*value, _ map[string]*value) (*value, error) {
	if len(args) < 1 || len(args) > 3 {
		return nil, py("TypeError", "range expected 1 to 3 arguments")
	}
	nums := make([]int64, len(args))
	for i, a := range args {
		n, ok := asInt(a)
		if !ok || a.k == vFloat {
			return nil, py("TypeError", "range arguments must be integers")
		}
		nums[i] = n
	}
	var start, stop, step int64
	step = 1
	switch len(nums) {
	case 1:
		stop = nums[0]
	case 2:
		start, stop = nums[0], nums[1]
	default:
		start, stop, step = nums[0], nums[1], nums[2]
	}
	if step == 0 {
		return nil, py("ValueError", "range() arg 3 must not be zero")
	}
	return &value{k: vRange, rng: rangeObj{start, stop, step}}, nil
}

func bRepr(args []*value, _ map[string]*value) (*value, error) {
	if err := need(args, 1, "repr"); err != nil {
		return nil, err
	}
	return strVal(args[0].Repr()), nil
}

func bReversed(args []*value, _ map[string]*value) (*value, error) {
	if err := need(args, 1, "reversed"); err != nil {
		return nil, err
	}
	v := args[0]
	if v.k == vRange {
		r := v.rng
		// last value, then step backward
		n := rangeLen(r)
		if n == 0 {
			return &value{k: vIter, iter: func() (*value, bool, error) { return nil, false, nil }}, nil
		}
		i := r.start + (n-1)*r.step
		left := n
		return &value{k: vIter, iter: func() (*value, bool, error) {
			if left == 0 {
				return nil, false, nil
			}
			cur := i
			i -= r.step
			left--
			return intVal(cur), true, nil
		}}, nil
	}
	items, err := collect(v)
	if err != nil {
		return nil, err
	}
	i := len(items) - 1
	return &value{k: vIter, iter: func() (*value, bool, error) {
		if i < 0 {
			return nil, false, nil
		}
		item := items[i]
		i--
		return item, true, nil
	}}, nil
}

func bRound(args []*value, _ map[string]*value) (*value, error) {
	if err := need(args, 1, "round"); err != nil {
		return nil, err
	}
	if !isNum(args[0]) {
		return nil, py("TypeError", "type does not define __round__")
	}
	f, isFloat := num(args[0])
	nd := 0
	toInt := len(args) < 2 || args[1].k == vNone
	if !toInt {
		n, ok := asInt(args[1])
		if !ok {
			return nil, py("TypeError", "round ndigits must be an integer")
		}
		nd = int(n)
	}
	if !isFloat {
		n := int64(f)
		if toInt || nd >= 0 {
			return intVal(n), nil
		}
		return intVal(roundIntNeg(n, -nd)), nil
	}
	var scaled, out float64
	if nd < 0 {
		step := math.Pow10(-nd)
		scaled = f / step
		rounded := roundHalfEven(scaled)
		out = rounded * step
	} else {
		p := math.Pow10(nd)
		scaled = f * p
		rounded := roundHalfEven(scaled)
		out = rounded / p
	}
	if toInt {
		return intVal(int64(math.Round(out))), nil
	}
	return floatVal(out), nil
}

func roundHalfEven(scaled float64) float64 {
	floor := math.Floor(scaled)
	diff := scaled - floor
	switch {
	case diff > 0.5:
		return floor + 1
	case diff < 0.5:
		return floor
	default:
		if int64(floor)%2 == 0 {
			return floor
		}
		return floor + 1
	}
}

func roundIntNeg(n int64, k int) int64 {
	if k <= 0 {
		return n
	}
	if k > 18 {
		return 0
	}
	div := int64(1)
	for i := 0; i < k; i++ {
		div *= 10
	}
	q := n / div
	r := n % div
	if r < 0 {
		r = -r
	}
	if r*2 > div || (r*2 == div && q%2 != 0) {
		if n >= 0 {
			q++
		} else {
			q--
		}
	}
	return q * div
}

func bSlice(args []*value, _ map[string]*value) (*value, error) {
	if len(args) < 1 || len(args) > 3 {
		return nil, py("TypeError", "slice expected 1 to 3 arguments")
	}
	sl := &sliceObj{}
	switch len(args) {
	case 1:
		sl.stop = args[0]
	case 2:
		sl.start, sl.stop = args[0], args[1]
	default:
		sl.start, sl.stop, sl.step = args[0], args[1], args[2]
	}
	return &value{k: vSlice, sl: sl}, nil
}

func bSorted(args []*value, kw map[string]*value) (*value, error) {
	if err := need(args, 1, "sorted"); err != nil {
		return nil, err
	}
	items, err := collect(args[0])
	if err != nil {
		return nil, err
	}
	var keyf *value
	if k, ok := kw["key"]; ok && k.k != vNone {
		keyf = k
	}
	reverse := false
	if r, ok := kw["reverse"]; ok {
		reverse = r.truth()
	}
	keys := make([]*value, len(items))
	for i, item := range items {
		if keyf == nil {
			keys[i] = item
			continue
		}
		v, err := callVal(keyf, []*value{item}, nil)
		if err != nil {
			return nil, err
		}
		keys[i] = v
	}
	idx := make([]int, len(items))
	for i := range idx {
		idx[i] = i
	}
	sort.SliceStable(idx, func(i, j int) bool {
		c, err := compare(keys[idx[i]], keys[idx[j]])
		if err != nil {
			c = 0
		}
		if reverse {
			return c > 0
		}
		return c < 0
	})
	out := make([]*value, len(items))
	for i, at := range idx {
		out[i] = items[at]
	}
	return listVal(out), nil
}

func bStr(args []*value, _ map[string]*value) (*value, error) {
	if len(args) == 0 {
		return strVal(""), nil
	}
	return strVal(args[0].String()), nil
}

func bSum(args []*value, _ map[string]*value) (*value, error) {
	if err := need(args, 1, "sum"); err != nil {
		return nil, err
	}
	total := intVal(0)
	if len(args) > 1 {
		total = args[1]
	}
	if total.k == vStr {
		return nil, py("TypeError", "sum() can't sum strings")
	}
	it, err := iterate(args[0])
	if err != nil {
		return nil, err
	}
	for {
		item, ok, err := it()
		if err != nil {
			return nil, err
		}
		if !ok {
			return total, nil
		}
		if item.k == vStr {
			return nil, py("TypeError", "sum() can't sum strings")
		}
		total, err = addValues(total, item)
		if err != nil {
			return nil, err
		}
	}
}

func bZip(args []*value, _ map[string]*value) (*value, error) {
	its := make([]func() (*value, bool, error), len(args))
	for i, a := range args {
		it, err := iterate(a)
		if err != nil {
			return nil, err
		}
		its[i] = it
	}
	return &value{k: vIter, iter: func() (*value, bool, error) {
		row := make([]*value, len(its))
		for i, it := range its {
			item, ok, err := it()
			if err != nil || !ok {
				return nil, ok, err
			}
			row[i] = item
		}
		return tupleVal(row), true, nil
	}}, nil
}

func bPrint(log func(string)) func([]*value, map[string]*value) (*value, error) {
	return func(args []*value, _ map[string]*value) (*value, error) {
		parts := make([]string, len(args))
		for i, a := range args {
			parts[i] = a.String()
		}
		if log != nil {
			log(strings.Join(parts, " "))
		}
		return none, nil
	}
}

func bSleep(args []*value, _ map[string]*value) (*value, error) {
	sec := 0.0
	if len(args) > 0 {
		if !isNum(args[0]) {
			return nil, py("TypeError", "sleep() argument must be a number")
		}
		sec, _ = num(args[0])
	}
	return &value{k: vCoro, coroSafe: true, coro: func() (*value, error) {
		if sec > 0 {
			time.Sleep(time.Duration(sec * float64(time.Second)))
		}
		return none, nil
	}}, nil
}

const (
	defaultGatherConcurrency = 8
	maxGatherConcurrency     = 16
)

func bGather(args []*value, kw map[string]*value) (*value, error) {
	returnExceptions := false
	limit := defaultGatherConcurrency
	for name, v := range kw {
		switch name {
		case "return_exceptions":
			returnExceptions = v.truth()
		case "max_concurrency":
			if v.k == vBool {
				return nil, py("TypeError", "max_concurrency must be an integer")
			}
			n, ok := asInt(v)
			if !ok {
				return nil, py("TypeError", "max_concurrency must be an integer")
			}
			if n < 1 {
				return nil, py("ValueError", "max_concurrency must be a positive integer")
			}
			if n > maxGatherConcurrency {
				n = maxGatherConcurrency
			}
			limit = int(n)
		default:
			return nil, py("TypeError", "gather() got an unexpected keyword argument '"+name+"'")
		}
	}
	var coros []*value
	if len(args) == 1 && args[0].k != vCoro {
		if _, err := iterate(args[0]); err != nil {
			return nil, py("TypeError", "gather() expects coroutines or an iterable of coroutines")
		}
		items, err := collect(args[0])
		if err != nil {
			return nil, err
		}
		coros = items
	} else {
		coros = args
	}
	allSafe := true
	for _, c := range coros {
		if c.k != vCoro || c.coro == nil {
			return nil, py("TypeError", "gather() arguments must be awaitable coroutines")
		}
		if !c.coroSafe {
			allSafe = false
		}
	}
	items := append([]*value(nil), coros...)
	return &value{k: vCoro, coroSafe: allSafe, coro: func() (*value, error) {
		if len(items) == 0 {
			return listVal(nil), nil
		}
		results := make([]*value, len(items))
		errs := make([]error, len(items))

		var wg sync.WaitGroup
		sem := make(chan struct{}, limit)
		for i, c := range items {
			if !c.coroSafe {
				continue
			}
			idx := i
			coro := c
			wg.Add(1)
			go func() {
				defer wg.Done()
				sem <- struct{}{}
				defer func() { <-sem }()
				results[idx], errs[idx] = coro.coro()
			}()
		}
		// Run non-concurrent-safe user async functions sequentially on the interpreter goroutine.
		for i, c := range items {
			if c.coroSafe {
				continue
			}
			results[i], errs[i] = c.coro()
		}
		wg.Wait()

		for i, err := range errs {
			if err == nil {
				if results[i] == nil {
					results[i] = none
				}
				continue
			}
			if !returnExceptions {
				return nil, err
			}
			if pe, ok := err.(*pyExc); ok {
				results[i] = &value{k: vExc, exc: pe, s: pe.typ}
			} else {
				pe := py("RuntimeError", err.Error())
				results[i] = &value{k: vExc, exc: pe, s: pe.typ}
			}
		}
		return listVal(results), nil
	}}, nil
}

func jsonModule() *value {
	return &value{k: vModule, s: "json", attr: func(name string) (*value, error) {
		switch name {
		case "loads":
			return &value{k: vBuiltin, s: "loads", builtin: func(args []*value, _ map[string]*value) (*value, error) {
				if err := need(args, 1, "loads"); err != nil {
					return nil, err
				}
				if args[0].k != vStr {
					return nil, py("TypeError", "the JSON object must be str")
				}
				return loadJSON(args[0].s)
			}}, nil
		case "dumps":
			return &value{k: vBuiltin, s: "dumps", builtin: func(args []*value, _ map[string]*value) (*value, error) {
				if err := need(args, 1, "dumps"); err != nil {
					return nil, err
				}
				s, err := dumpJSON(args[0])
				if err != nil {
					return nil, err
				}
				return strVal(s), nil
			}}, nil
		default:
			return nil, py("AttributeError", "module 'json' has no attribute '"+name+"'")
		}
	}}
}

func reModule() *value {
	return &value{k: vModule, s: "re", attr: func(name string) (*value, error) {
		switch name {
		case "IGNORECASE":
			return intVal(2), nil
		case "MULTILINE":
			return intVal(8), nil
		case "DOTALL":
			return intVal(16), nil
		case "compile":
			return reFn("compile", func(pat string, flags int64, _ []*value) (*value, error) {
				if _, err := compileRE(pat, flags); err != nil {
					return nil, err
				}
				return &value{k: vPat, s: pat, i: flags}, nil
			}), nil
		case "escape":
			return &value{k: vBuiltin, s: "escape", builtin: func(args []*value, _ map[string]*value) (*value, error) {
				if err := need(args, 1, "escape"); err != nil {
					return nil, err
				}
				return strVal(reEscape(args[0].String())), nil
			}}, nil
		case "search", "match", "fullmatch", "findall", "split", "sub":
			kind := name
			return reFn(kind, func(pat string, flags int64, args []*value) (*value, error) {
				re, err := compileRE(pat, flags)
				if err != nil {
					return nil, err
				}
				return applyRE(kind, re, args)
			}), nil
		default:
			return nil, py("AttributeError", "module 're' has no attribute '"+name+"'")
		}
	}}
}

func reFn(name string, run func(pat string, flags int64, args []*value) (*value, error)) *value {
	return &value{k: vBuiltin, s: name, builtin: func(args []*value, kw map[string]*value) (*value, error) {
		if len(args) < 1 || args[0].k != vStr {
			return nil, py("TypeError", name+" pattern must be a string")
		}
		flags := int64(0)
		if f, ok := kw["flags"]; ok {
			n, ok := asInt(f)
			if !ok {
				return nil, py("TypeError", "flags must be an integer")
			}
			flags = n
		}
		return run(args[0].s, flags, args[1:])
	}}
}

func compileRE(pat string, flags int64) (*regexp.Regexp, error) {
	var b strings.Builder
	if flags&2 != 0 {
		b.WriteString("(?i)")
	}
	if flags&8 != 0 {
		b.WriteString("(?m)")
	}
	if flags&16 != 0 {
		b.WriteString("(?s)")
	}
	b.WriteString(pat)
	re, err := regexp.Compile(b.String())
	if err != nil {
		return nil, py("error", err.Error())
	}
	return re, nil
}

func applyRE(kind string, re *regexp.Regexp, args []*value) (*value, error) {
	if kind == "sub" {
		if len(args) < 2 || args[1].k != vStr {
			return nil, py("TypeError", "sub expected a string")
		}
		repl := args[0]
		s := args[1].s
		count := 0
		if len(args) > 2 {
			n, ok := asInt(args[2])
			if !ok {
				return nil, py("TypeError", "count must be an integer")
			}
			count = int(n)
		}
		return strVal(reSub(re, repl, s, count)), nil
	}
	if len(args) < 1 || args[0].k != vStr {
		return nil, py("TypeError", kind+" expected a string")
	}
	s := args[0].s
	switch kind {
	case "search":
		idx := re.FindStringSubmatchIndex(s)
		if idx == nil {
			return none, nil
		}
		return makeMatch(s, idx), nil
	case "match":
		idx := re.FindStringSubmatchIndex(s)
		if idx == nil || idx[0] != 0 {
			return none, nil
		}
		return makeMatch(s, idx), nil
	case "fullmatch":
		idx := re.FindStringSubmatchIndex(s)
		if idx == nil || idx[0] != 0 || idx[1] != len(s) {
			return none, nil
		}
		return makeMatch(s, idx), nil
	case "findall":
		all := re.FindAllStringSubmatch(s, -1)
		ng := re.NumSubexp()
		items := []*value{}
		for _, g := range all {
			switch {
			case ng == 0:
				items = append(items, strVal(g[0]))
			case ng == 1:
				items = append(items, strVal(g[1]))
			default:
				row := make([]*value, ng)
				for i := 0; i < ng; i++ {
					row[i] = strVal(g[i+1])
				}
				items = append(items, tupleVal(row))
			}
		}
		return listVal(items), nil
	case "split":
		max := -1
		if len(args) > 1 {
			n, ok := asInt(args[1])
			if !ok {
				return nil, py("TypeError", "maxsplit must be an integer")
			}
			if n == 0 {
				max = -1
			} else {
				max = int(n) + 1
			}
		}
		parts := re.Split(s, max)
		items := make([]*value, len(parts))
		for i, p := range parts {
			items[i] = strVal(p)
		}
		return listVal(items), nil
	default:
		return nil, py("AttributeError", kind)
	}
}

func reSub(re *regexp.Regexp, repl *value, s string, count int) string {
	locs := re.FindAllStringSubmatchIndex(s, -1)
	if count > 0 && len(locs) > count {
		locs = locs[:count]
	}
	var b strings.Builder
	prev := 0
	for _, loc := range locs {
		b.WriteString(s[prev:loc[0]])
		if repl.k == vStr {
			b.WriteString(expandRepl(repl.s, s, loc))
		} else {
			mv := makeMatch(s, loc)
			got, err := callVal(repl, []*value{mv}, nil)
			if err == nil {
				b.WriteString(got.String())
			}
		}
		prev = loc[1]
	}
	b.WriteString(s[prev:])
	return b.String()
}

func expandRepl(repl, s string, loc []int) string {
	var b strings.Builder
	for i := 0; i < len(repl); i++ {
		if repl[i] == '\\' && i+1 < len(repl) {
			n := repl[i+1]
			if n >= '0' && n <= '9' {
				g := int(n - '0')
				if g*2+1 < len(loc) && loc[g*2] >= 0 {
					b.WriteString(s[loc[g*2]:loc[g*2+1]])
				}
				i++
				continue
			}
			if n == '\\' {
				b.WriteByte('\\')
				i++
				continue
			}
		}
		b.WriteByte(repl[i])
	}
	return b.String()
}

func makeMatch(s string, idx []int) *value {
	groups := []string{}
	spans := [][2]int{}
	for i := 0; i+1 < len(idx); i += 2 {
		if idx[i] < 0 {
			groups = append(groups, "")
			spans = append(spans, [2]int{-1, -1})
			continue
		}
		groups = append(groups, s[idx[i]:idx[i+1]])
		spans = append(spans, [2]int{utf8.RuneCountInString(s[:idx[i]]), utf8.RuneCountInString(s[:idx[i+1]])})
	}
	return &value{k: vMatch, s: s, groups: groups, spans: spans}
}

func reEscape(s string) string {
	var b strings.Builder
	for _, r := range s {
		if unicode.IsLetter(r) || unicode.IsDigit(r) || r == '_' {
			b.WriteRune(r)
			continue
		}
		b.WriteByte('\\')
		b.WriteRune(r)
	}
	return b.String()
}

func matchMethod(v *value, name string) (*value, error) {
	switch name {
	case "group":
		return methodVal("group", func(args []*value, _ map[string]*value) (*value, error) {
			if len(args) == 0 {
				return groupAt(v, intVal(0))
			}
			if len(args) == 1 {
				return groupAt(v, args[0])
			}
			items := make([]*value, len(args))
			for i, a := range args {
				g, err := groupAt(v, a)
				if err != nil {
					return nil, err
				}
				items[i] = g
			}
			return tupleVal(items), nil
		}), nil
	case "groups":
		return methodVal("groups", func(_ []*value, _ map[string]*value) (*value, error) {
			items := []*value{}
			for i := 1; i < len(v.groups); i++ {
				g, err := groupAt(v, intVal(int64(i)))
				if err != nil {
					return nil, err
				}
				items = append(items, g)
			}
			return tupleVal(items), nil
		}), nil
	case "span":
		return methodVal("span", func(args []*value, _ map[string]*value) (*value, error) {
			n := 0
			if len(args) > 0 {
				i, ok := asInt(args[0])
				if !ok {
					return nil, py("TypeError", "span index must be an integer")
				}
				n = int(i)
			}
			if n < 0 || n >= len(v.spans) {
				return nil, py("IndexError", "no such group")
			}
			return tupleVal([]*value{intVal(int64(v.spans[n][0])), intVal(int64(v.spans[n][1]))}), nil
		}), nil
	default:
		return nil, py("AttributeError", "match object has no attribute '"+name+"'")
	}
}

func groupAt(v, idx *value) (*value, error) {
	n := 0
	if idx != nil {
		i, ok := asInt(idx)
		if !ok {
			return nil, py("TypeError", "group index must be an integer")
		}
		n = int(i)
	}
	if n < 0 || n >= len(v.groups) {
		return nil, py("IndexError", "no such group")
	}
	if v.spans[n][0] < 0 {
		return none, nil
	}
	return strVal(v.groups[n]), nil
}

func patMethod(v *value, name string) (*value, error) {
	switch name {
	case "search", "match", "fullmatch", "findall", "split", "sub":
		kind := name
		return methodVal(kind, func(args []*value, _ map[string]*value) (*value, error) {
			re, err := compileRE(v.s, v.i)
			if err != nil {
				return nil, err
			}
			return applyRE(kind, re, args)
		}), nil
	default:
		return nil, py("AttributeError", "pattern has no attribute '"+name+"'")
	}
}

func memModule(fn func(op, key, rawJSON string) (string, bool, error)) *value {
	if fn == nil {
		local := map[string]string{}
		fn = func(op, key, rawJSON string) (string, bool, error) {
			key = strings.TrimSpace(key)
			switch op {
			case "set":
				if key == "" {
					return "", false, py("ValueError", "Key is required")
				}
				local[key] = rawJSON
				return "", true, nil
			case "get":
				if key == "" {
					return "", false, nil
				}
				v, ok := local[key]
				return v, ok, nil
			case "has":
				if key == "" {
					return "", false, nil
				}
				_, ok := local[key]
				return "", ok, nil
			case "delete":
				if key == "" {
					return "", false, nil
				}
				_, ok := local[key]
				delete(local, key)
				return "", ok, nil
			case "keys":
				ks := make([]string, 0, len(local))
				for k := range local {
					ks = append(ks, k)
				}
				sort.Strings(ks)
				b, _ := json.Marshal(ks)
				return string(b), true, nil
			case "clear":
				n := len(local)
				local = map[string]string{}
				return strconv.Itoa(n), true, nil
			default:
				return "", false, py("ValueError", "unknown mem op: "+op)
			}
		}
	}
	return &value{k: vModule, s: "mem", attr: func(name string) (*value, error) {
		if strings.HasPrefix(name, "_") {
			return nil, py("AttributeError", "access to private attribute '"+name+"' is not allowed in execute")
		}
		switch name {
		case "set":
			return &value{k: vBuiltin, s: "set", builtin: func(args []*value, _ map[string]*value) (*value, error) {
				if err := need(args, 2, "mem.set"); err != nil {
					return nil, err
				}
				if args[0].k != vStr {
					return nil, py("TypeError", "mem.set() key must be str")
				}
				raw, err := dumpJSON(args[1])
				if err != nil {
					return nil, err
				}
				if _, _, err := fn("set", args[0].s, raw); err != nil {
					return nil, py("RuntimeError", err.Error())
				}
				return none, nil
			}}, nil
		case "get":
			return &value{k: vBuiltin, s: "get", builtin: func(args []*value, _ map[string]*value) (*value, error) {
				if err := need(args, 1, "mem.get"); err != nil {
					return nil, err
				}
				if args[0].k != vStr {
					return nil, py("TypeError", "mem.get() key must be str")
				}
				def := none
				if len(args) > 1 {
					def = args[1]
				}
				raw, ok, err := fn("get", args[0].s, "")
				if err != nil {
					return nil, py("RuntimeError", err.Error())
				}
				if !ok {
					return def, nil
				}
				return loadJSON(raw)
			}}, nil
		case "has":
			return &value{k: vBuiltin, s: "has", builtin: func(args []*value, _ map[string]*value) (*value, error) {
				if err := need(args, 1, "mem.has"); err != nil {
					return nil, err
				}
				if args[0].k != vStr {
					return nil, py("TypeError", "mem.has() key must be str")
				}
				_, ok, err := fn("has", args[0].s, "")
				if err != nil {
					return nil, py("RuntimeError", err.Error())
				}
				return boolVal(ok), nil
			}}, nil
		case "delete":
			return &value{k: vBuiltin, s: "delete", builtin: func(args []*value, _ map[string]*value) (*value, error) {
				if err := need(args, 1, "mem.delete"); err != nil {
					return nil, err
				}
				if args[0].k != vStr {
					return nil, py("TypeError", "mem.delete() key must be str")
				}
				_, ok, err := fn("delete", args[0].s, "")
				if err != nil {
					return nil, py("RuntimeError", err.Error())
				}
				return boolVal(ok), nil
			}}, nil
		case "keys":
			return &value{k: vBuiltin, s: "keys", builtin: func(args []*value, _ map[string]*value) (*value, error) {
				raw, _, err := fn("keys", "", "")
				if err != nil {
					return nil, py("RuntimeError", err.Error())
				}
				var ks []string
				if raw != "" {
					if err := json.Unmarshal([]byte(raw), &ks); err != nil {
						return nil, py("ValueError", err.Error())
					}
				}
				items := make([]*value, len(ks))
				for i, k := range ks {
					items[i] = strVal(k)
				}
				return listVal(items), nil
			}}, nil
		case "clear":
			return &value{k: vBuiltin, s: "clear", builtin: func(args []*value, _ map[string]*value) (*value, error) {
				raw, _, err := fn("clear", "", "")
				if err != nil {
					return nil, py("RuntimeError", err.Error())
				}
				n, _ := strconv.Atoi(raw)
				return intVal(int64(n)), nil
			}}, nil
		default:
			return nil, py("AttributeError", "module 'mem' has no attribute '"+name+"'")
		}
	}}
}

func toolsModule(call func(string, map[string]any) (map[string]any, error)) *value {
	names := []string{"read_file", "write_file", "edit_file", "run_command", "manage_task", "list_dir", "grep_search", "find_by_name", "code_outline", "session_memory", "manage_plan"}
	return &value{k: vModule, s: "tools", attr: func(name string) (*value, error) {
		if strings.HasPrefix(name, "_") {
			return nil, py("AttributeError", "access to private attribute '"+name+"' is not allowed in execute")
		}
		allowed := false
		for _, tool := range names {
			if tool == name {
				allowed = true
				break
			}
		}
		if !allowed {
			if idx := strings.Index(name, "__"); idx > 0 && idx+2 < len(name) {
				allowed = true
			}
		}
		if !allowed {
			return nil, py("AttributeError", "module 'tools' has no attribute '"+name+"'")
		}
		toolName := name
		return &value{k: vBuiltin, s: toolName, builtin: func(args []*value, kwargs map[string]*value) (*value, error) {
			var raw map[string]any
			switch {
			case len(args) == 1 && len(kwargs) == 0 && args[0].k == vDict:
				raw = args[0].goMap()
			case len(args) == 0 && len(kwargs) > 0:
				raw = make(map[string]any, len(kwargs))
				for k, v := range kwargs {
					raw[k] = v.goValue()
				}
			case len(args) == 0 && len(kwargs) == 0:
				raw = map[string]any{}
			default:
				return nil, py("TypeError", "tool arguments must be a single dict or keyword arguments (e.g. tools.read_file({\"Path\": ...}) or tools.read_file(Path=...))")
			}
			return &value{k: vCoro, coroSafe: true, coro: func() (*value, error) {
				if call == nil {
					return nil, py("RuntimeError", "no tool host")
				}
				got, err := call(toolName, raw)
				if err != nil {
					return nil, err
				}
				return fromGo(got), nil
			}}, nil
		}}, nil
	}}
}

func strMethod(v *value, name string) (*value, error) {
	switch name {
	case "upper":
		return methodVal(name, func(_ []*value, _ map[string]*value) (*value, error) {
			return strVal(strings.ToUpper(v.s)), nil
		}), nil
	case "lower":
		return methodVal(name, func(_ []*value, _ map[string]*value) (*value, error) {
			return strVal(strings.ToLower(v.s)), nil
		}), nil
	case "strip":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			if len(args) == 0 {
				return strVal(strings.TrimSpace(v.s)), nil
			}
			return strVal(strings.Trim(v.s, args[0].String())), nil
		}), nil
	case "lstrip":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			if len(args) == 0 {
				return strVal(strings.TrimLeftFunc(v.s, unicode.IsSpace)), nil
			}
			return strVal(strings.TrimLeft(v.s, args[0].String())), nil
		}), nil
	case "rstrip":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			if len(args) == 0 {
				return strVal(strings.TrimRightFunc(v.s, unicode.IsSpace)), nil
			}
			return strVal(strings.TrimRight(v.s, args[0].String())), nil
		}), nil
	case "splitlines":
		return methodVal(name, func(args []*value, kwargs map[string]*value) (*value, error) {
			keepends := false
			if len(args) >= 1 {
				keepends = args[0].truth()
			} else if kw, ok := kwargs["keepends"]; ok {
				keepends = kw.truth()
			}
			s := v.s
			var items []*value
			start := 0
			for i := 0; i < len(s); i++ {
				if s[i] == '\r' || s[i] == '\n' {
					end := i
					next := i + 1
					if s[i] == '\r' && i+1 < len(s) && s[i+1] == '\n' {
						next = i + 2
					}
					if keepends {
						items = append(items, strVal(s[start:next]))
					} else {
						items = append(items, strVal(s[start:end]))
					}
					start = next
					i = next - 1
				}
			}
			if start < len(s) {
				items = append(items, strVal(s[start:]))
			}
			if items == nil {
				items = []*value{}
			}
			return listVal(items), nil
		}), nil
	case "split":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			var parts []string
			if len(args) == 0 || args[0].k == vNone {
				parts = strings.Fields(v.s)
			} else {
				parts = strings.Split(v.s, args[0].String())
			}
			items := make([]*value, len(parts))
			for i, p := range parts {
				items[i] = strVal(p)
			}
			return listVal(items), nil
		}), nil
	case "join":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			if err := need(args, 1, "join"); err != nil {
				return nil, err
			}
			items, err := collect(args[0])
			if err != nil {
				return nil, err
			}
			parts := make([]string, len(items))
			for i, item := range items {
				if item.k != vStr {
					return nil, py("TypeError", "sequence item not a str")
				}
				parts[i] = item.s
			}
			return strVal(strings.Join(parts, v.s)), nil
		}), nil
	case "replace":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			if len(args) < 2 {
				return nil, py("TypeError", "replace expected at least 2 arguments")
			}
			n := -1
			if len(args) > 2 {
				c, ok := asInt(args[2])
				if !ok {
					return nil, py("TypeError", "count must be an integer")
				}
				n = int(c)
			}
			return strVal(strings.Replace(v.s, args[0].String(), args[1].String(), n)), nil
		}), nil
	case "startswith":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			if err := need(args, 1, "startswith"); err != nil {
				return nil, err
			}
			return boolVal(strings.HasPrefix(v.s, args[0].String())), nil
		}), nil
	case "endswith":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			if err := need(args, 1, "endswith"); err != nil {
				return nil, err
			}
			return boolVal(strings.HasSuffix(v.s, args[0].String())), nil
		}), nil
	case "find":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			if err := need(args, 1, "find"); err != nil {
				return nil, err
			}
			return intVal(int64(strings.Index(v.s, args[0].String()))), nil
		}), nil
	case "count":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			if err := need(args, 1, "count"); err != nil {
				return nil, err
			}
			return intVal(int64(strings.Count(v.s, args[0].String()))), nil
		}), nil
	default:
		return nil, py("AttributeError", "'str' object has no attribute '"+name+"'")
	}
}

func listMethod(v *value, name string) (*value, error) {
	switch name {
	case "append":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			if err := need(args, 1, "append"); err != nil {
				return nil, err
			}
			v.list = append(v.list, args[0])
			return none, nil
		}), nil
	case "extend":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			if err := need(args, 1, "extend"); err != nil {
				return nil, err
			}
			items, err := collect(args[0])
			if err != nil {
				return nil, err
			}
			v.list = append(v.list, items...)
			return none, nil
		}), nil
	case "pop":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			if len(v.list) == 0 {
				return nil, py("IndexError", "pop from empty list")
			}
			i := len(v.list) - 1
			if len(args) > 0 {
				n, ok := asInt(args[0])
				if !ok {
					return nil, py("TypeError", "integer argument expected")
				}
				at, ok := normIndex(len(v.list), int(n))
				if !ok {
					return nil, py("IndexError", "pop index out of range")
				}
				i = at
			}
			item := v.list[i]
			v.list = append(v.list[:i], v.list[i+1:]...)
			return item, nil
		}), nil
	case "insert":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			if len(args) < 2 {
				return nil, py("TypeError", "insert expected 2 arguments")
			}
			n, ok := asInt(args[0])
			if !ok {
				return nil, py("TypeError", "integer argument expected")
			}
			i := int(n)
			if i < 0 {
				i += len(v.list)
			}
			if i < 0 {
				i = 0
			}
			if i > len(v.list) {
				i = len(v.list)
			}
			v.list = append(v.list, nil)
			copy(v.list[i+1:], v.list[i:])
			v.list[i] = args[1]
			return none, nil
		}), nil
	case "sort":
		return methodVal(name, func(_ []*value, kw map[string]*value) (*value, error) {
			sorted, err := bSorted([]*value{v}, kw)
			if err != nil {
				return nil, err
			}
			v.list = sorted.list
			return none, nil
		}), nil
	case "reverse":
		return methodVal(name, func(_ []*value, _ map[string]*value) (*value, error) {
			for i, j := 0, len(v.list)-1; i < j; i, j = i+1, j-1 {
				v.list[i], v.list[j] = v.list[j], v.list[i]
			}
			return none, nil
		}), nil
	case "count":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			if err := need(args, 1, "count"); err != nil {
				return nil, err
			}
			n := 0
			for _, item := range v.list {
				if equal(item, args[0]) {
					n++
				}
			}
			return intVal(int64(n)), nil
		}), nil
	case "copy":
		return methodVal(name, func(_ []*value, _ map[string]*value) (*value, error) {
			return listVal(append([]*value{}, v.list...)), nil
		}), nil
	default:
		return nil, py("AttributeError", "'list' object has no attribute '"+name+"'")
	}
}

func dictMethod(v *value, name string) (*value, error) {
	switch name {
	case "get":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			if err := need(args, 1, "get"); err != nil {
				return nil, err
			}
			if got, ok := v.dict.get(args[0]); ok {
				return got, nil
			}
			if len(args) > 1 {
				return args[1], nil
			}
			return none, nil
		}), nil
	case "keys":
		return methodVal(name, func(_ []*value, _ map[string]*value) (*value, error) {
			items := make([]*value, len(v.dict.pairs))
			for i, p := range v.dict.pairs {
				items[i] = p.k
			}
			return listVal(items), nil
		}), nil
	case "values":
		return methodVal(name, func(_ []*value, _ map[string]*value) (*value, error) {
			items := make([]*value, len(v.dict.pairs))
			for i, p := range v.dict.pairs {
				items[i] = p.v
			}
			return listVal(items), nil
		}), nil
	case "items":
		return methodVal(name, func(_ []*value, _ map[string]*value) (*value, error) {
			items := make([]*value, len(v.dict.pairs))
			for i, p := range v.dict.pairs {
				items[i] = tupleVal([]*value{p.k, p.v})
			}
			return listVal(items), nil
		}), nil
	case "update":
		return methodVal(name, func(args []*value, kw map[string]*value) (*value, error) {
			if len(args) > 0 {
				other, err := bDict(args[:1], nil)
				if err != nil {
					return nil, err
				}
				for _, p := range other.dict.pairs {
					v.dict.set(p.k, p.v)
				}
			}
			for name, item := range kw {
				v.dict.set(strVal(name), item)
			}
			return none, nil
		}), nil
	case "pop":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			if err := need(args, 1, "pop"); err != nil {
				return nil, err
			}
			got, ok := v.dict.get(args[0])
			if !ok {
				if len(args) > 1 {
					return args[1], nil
				}
				return nil, py("KeyError", args[0].Repr())
			}
			v.dict.del(args[0])
			return got, nil
		}), nil
	case "setdefault":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			if err := need(args, 1, "setdefault"); err != nil {
				return nil, err
			}
			if got, ok := v.dict.get(args[0]); ok {
				return got, nil
			}
			val := none
			if len(args) > 1 {
				val = args[1]
			}
			v.dict.set(args[0], val)
			return val, nil
		}), nil
	default:
		return nil, py("AttributeError", "'dict' object has no attribute '"+name+"'")
	}
}

func setMethod(v *value, name string) (*value, error) {
	if v.frozen && (name == "add" || name == "remove" || name == "discard") {
		return nil, py("AttributeError", "'frozenset' object has no attribute '"+name+"'")
	}
	switch name {
	case "add":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			if err := need(args, 1, "add"); err != nil {
				return nil, err
			}
			v.set.add(args[0])
			return none, nil
		}), nil
	case "remove":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			if err := need(args, 1, "remove"); err != nil {
				return nil, err
			}
			if !v.set.has(args[0]) {
				return nil, py("KeyError", args[0].Repr())
			}
			key := dictKey(args[0])
			delete(v.set.vals, key)
			order := v.set.order[:0]
			for _, k := range v.set.order {
				if k != key {
					order = append(order, k)
				}
			}
			v.set.order = order
			return none, nil
		}), nil
	case "discard":
		return methodVal(name, func(args []*value, _ map[string]*value) (*value, error) {
			if err := need(args, 1, "discard"); err != nil {
				return nil, err
			}
			if !v.set.has(args[0]) {
				return none, nil
			}
			remove, err := setMethod(v, "remove")
			if err != nil {
				return nil, err
			}
			return remove.method([]*value{args[0]}, nil)
		}), nil
	default:
		return nil, py("AttributeError", "'set' object has no attribute '"+name+"'")
	}
}
