package codemode

import (
	"fmt"
	"strconv"
	"strings"
)

type parser struct {
	toks   []token
	i      int
	err    error
	closed bool
}

func parse(src string) ([]stmt, error) {
	toks, err := lexAll(src)
	if err != nil {
		return nil, err
	}
	p := &parser{toks: toks}
	var body []stmt
	p.skipNL()
	for !p.peek(tkEOF) && p.err == nil {
		body = append(body, p.stmt())
		p.skipNL()
	}
	if p.err != nil {
		return nil, p.err
	}
	return body, nil
}

func (p *parser) stmt() stmt {
	s := p.parseStmt()
	if p.closed {
		p.closed = false
		return s
	}
	p.endStmt()
	return s
}

func (p *parser) parseStmt() stmt {
	switch {
	case p.acceptKw("if"):
		return p.ifRest()
	case p.acceptKw("while"):
		return p.whileRest()
	case p.acceptKw("for"):
		return p.forRest()
	case p.acceptKw("try"):
		return p.tryRest()
	case p.acceptKw("def"):
		return p.funcRest(false)
	case p.acceptKw("async"):
		if p.acceptKw("def") {
			return p.funcRest(true)
		}
		if p.acceptKw("for") {
			return p.forRest()
		}
		p.fail("expected def")
		return &passStmt{}
	case p.acceptKw("return"):
		var v expr
		if !p.atEnd() {
			v = p.exprList()
		}
		return &returnStmt{v}
	case p.acceptKw("raise"):
		var v expr
		if !p.atEnd() {
			v = p.expr()
		}
		return &raiseStmt{v}
	case p.acceptKw("assert"):
		test := p.expr()
		var msg expr
		if p.acceptOp(",") {
			msg = p.expr()
		}
		return &assertStmt{test, msg}
	case p.acceptKw("pass"):
		return &passStmt{}
	case p.acceptKw("break"):
		return &breakStmt{}
	case p.acceptKw("continue"):
		return &contStmt{}
	case p.kw("import") || p.kw("from"):
		p.advance()
		p.fail("imports are not allowed in execute; use tools.*, json, or re instead")
		return &passStmt{}
	case p.kw("class") || p.kw("with") || p.kw("match") || p.kw("del") || p.kw("global") || p.kw("nonlocal") || p.kw("yield"):
		word := p.advance().lit
		p.fail(word + " is not supported in execute")
		return &passStmt{}
	case p.peekOp("@"):
		p.advance()
		p.fail("decorators are not supported in execute")
		return &passStmt{}
	default:
		return p.small()
	}
}

func (p *parser) small() stmt {
	e := p.exprList()
	if p.acceptOp("=") {
		targets := []expr{e}
		for {
			rhs := p.exprList()
			if p.acceptOp("=") {
				targets = append(targets, rhs)
				continue
			}
			return &assignStmt{targets, rhs}
		}
	}
	if p.isAug() {
		op := p.advance().lit
		return &augStmt{e, op, p.expr()}
	}
	return &exprStmt{e}
}

func (p *parser) ifRest() stmt {
	test := p.expr()
	p.expectOp(":")
	body := p.suite()
	st := &ifStmt{}
	st.clauses = append(st.clauses, ifClause{test, body})
	for p.acceptKw("elif") {
		t := p.expr()
		p.expectOp(":")
		b := p.suite()
		st.clauses = append(st.clauses, ifClause{t, b})
	}
	if p.acceptKw("else") {
		p.expectOp(":")
		st.orelse = p.suite()
	}
	return st
}

func (p *parser) whileRest() stmt {
	test := p.expr()
	p.expectOp(":")
	body := p.suite()
	var orelse []stmt
	if p.acceptKw("else") {
		p.expectOp(":")
		orelse = p.suite()
	}
	return &whileStmt{test, body, orelse}
}

func (p *parser) forRest() stmt {
	target := p.targetList()
	p.expectKw("in")
	iter := p.expr()
	p.expectOp(":")
	body := p.suite()
	var orelse []stmt
	if p.acceptKw("else") {
		p.expectOp(":")
		orelse = p.suite()
	}
	return &forStmt{target, iter, body, orelse}
}

func (p *parser) tryRest() stmt {
	p.expectOp(":")
	body := p.suite()
	st := &tryStmt{body: body}
	for p.acceptKw("except") {
		h := handler{}
		if !p.peekOp(":") {
			h.typ = p.expr()
			if p.acceptKw("as") {
				h.name = p.expectIdent()
			}
		}
		p.expectOp(":")
		h.body = p.suite()
		st.handlers = append(st.handlers, h)
	}
	if p.acceptKw("else") {
		p.expectOp(":")
		st.orelse = p.suite()
	}
	if p.acceptKw("finally") {
		p.expectOp(":")
		st.final = p.suite()
	}
	if len(st.handlers) == 0 && len(st.final) == 0 && p.err == nil {
		p.fail("expected except or finally")
	}
	return st
}

func (p *parser) funcRest(async bool) stmt {
	name := p.expectIdent()
	p.expectOp("(")
	params := p.params()
	p.expectOp(")")
	p.expectOp(":")
	body := p.suite()
	return &funcStmt{name, params, body, async}
}

func (p *parser) suite() []stmt {
	if !p.accept(tkNL) {
		body := []stmt{p.parseStmt()}
		p.closed = false
		return body
	}
	if !p.accept(tkIndent) {
		p.fail("expected an indented block")
		return nil
	}
	// A previous suite may have set closed. Statements in this block still need endStmt.
	p.closed = false
	var body []stmt
	for !p.peek(tkDedent) && !p.peek(tkEOF) && p.err == nil {
		body = append(body, p.stmt())
	}
	if !p.accept(tkDedent) && !p.peek(tkEOF) && p.err == nil {
		p.fail("expected dedent")
	}
	p.closed = true
	return body
}

func (p *parser) exprList() expr {
	e := p.expr()
	if !p.peekOp(",") {
		return e
	}
	elts := []expr{e}
	for p.acceptOp(",") {
		if p.peekOp("=") || p.isAug() || p.atEnd() || p.peekOp(")") || p.peekOp("]") || p.peekOp("}") || p.peekOp(":") || p.peekOp(";") {
			break
		}
		elts = append(elts, p.expr())
	}
	return &tupleExpr{elts}
}

func (p *parser) targetList() expr {
	e := p.primary()
	if !p.peekOp(",") {
		return e
	}
	elts := []expr{e}
	for p.acceptOp(",") {
		if p.kw("in") || p.atEnd() || p.peekOp(":") {
			break
		}
		elts = append(elts, p.primary())
	}
	return &tupleExpr{elts}
}

func (p *parser) expr() expr {
	if p.acceptKw("lambda") {
		return p.lambdaRest()
	}
	return p.ifExp()
}

func (p *parser) lambdaRest() expr {
	var params []param
	if !p.peekOp(":") {
		params = p.paramsUntil(":")
	}
	p.expectOp(":")
	return &lambdaExpr{params, p.expr()}
}

func (p *parser) ifExp() expr {
	e := p.orExpr()
	if !p.kw("if") {
		return e
	}
	p.advance()
	test := p.orExpr()
	p.expectKw("else")
	return &ifExpr{e, test, p.expr()}
}

func (p *parser) orExpr() expr {
	e := p.andExpr()
	for p.acceptKw("or") {
		e = &boolExpr{"or", e, p.andExpr()}
	}
	return e
}

func (p *parser) andExpr() expr {
	e := p.notExpr()
	for p.acceptKw("and") {
		e = &boolExpr{"and", e, p.notExpr()}
	}
	return e
}

func (p *parser) notExpr() expr {
	if p.acceptKw("not") {
		return &unaryExpr{"not", p.notExpr()}
	}
	return p.comparison()
}

func (p *parser) comparison() expr {
	left := p.bor()
	var ops []string
	var rest []expr
	for {
		op := ""
		switch {
		case p.acceptKw("not"):
			if !p.acceptKw("in") {
				p.fail("expected in")
				return left
			}
			op = "not in"
		case p.acceptKw("in"):
			op = "in"
		case p.acceptKw("is"):
			if p.acceptKw("not") {
				op = "is not"
			} else {
				op = "is"
			}
		case p.acceptOp("<"):
			op = "<"
		case p.acceptOp(">"):
			op = ">"
		case p.acceptOp("<="):
			op = "<="
		case p.acceptOp(">="):
			op = ">="
		case p.acceptOp("=="):
			op = "=="
		case p.acceptOp("!="):
			op = "!="
		default:
			if len(ops) == 0 {
				return left
			}
			return &cmpExpr{left, ops, rest}
		}
		ops = append(ops, op)
		rest = append(rest, p.bor())
	}
}

func (p *parser) bor() expr   { return p.binRight(p.bxor, "|") }
func (p *parser) bxor() expr  { return p.binRight(p.band, "^") }
func (p *parser) band() expr  { return p.binRight(p.shift, "&") }
func (p *parser) shift() expr { return p.binRight(p.arith, "<<", ">>") }
func (p *parser) arith() expr { return p.binRight(p.term, "+", "-") }
func (p *parser) term() expr  { return p.binRight(p.factor, "*", "/", "//", "%") }

func (p *parser) binRight(next func() expr, ops ...string) expr {
	e := next()
	for {
		matched := ""
		for _, op := range ops {
			if p.acceptOp(op) {
				matched = op
				break
			}
		}
		if matched == "" {
			return e
		}
		e = &binExpr{matched, e, next()}
	}
}

func (p *parser) factor() expr {
	if p.acceptOp("+") {
		return &unaryExpr{"+", p.factor()}
	}
	if p.acceptOp("-") {
		return &unaryExpr{"-", p.factor()}
	}
	if p.acceptOp("~") {
		return &unaryExpr{"~", p.factor()}
	}
	return p.power()
}

func (p *parser) power() expr {
	left := p.awaitExpr()
	if p.acceptOp("**") {
		return &binExpr{"**", left, p.factor()}
	}
	return left
}

func (p *parser) awaitExpr() expr {
	if p.acceptKw("await") {
		return &awaitExpr{p.awaitExpr()}
	}
	return p.primary()
}

func (p *parser) primary() expr {
	left := p.atom()
	for p.err == nil {
		switch {
		case p.acceptOp("("):
			args, kwargs := p.argList()
			p.expectOp(")")
			left = &callExpr{left, args, kwargs}
		case p.acceptOp("["):
			idx := p.subscript()
			p.expectOp("]")
			left = &indexExpr{left, idx}
		case p.acceptOp("."):
			left = &attrExpr{left, p.expectIdent()}
		default:
			return left
		}
	}
	return left
}

func (p *parser) atom() expr {
	switch {
	case p.acceptKw("True"):
		return &litExpr{boolVal(true)}
	case p.acceptKw("False"):
		return &litExpr{boolVal(false)}
	case p.acceptKw("None"):
		return &litExpr{none}
	case p.acceptKw("lambda"):
		return p.lambdaRest()
	case p.peek(tkNum):
		return &litExpr{parseNum(p.advance().lit)}
	case p.peek(tkStr):
		s := p.advance().lit
		for p.peek(tkStr) {
			s += p.advance().lit
		}
		return &litExpr{strVal(s)}
	case p.peek(tkFStr):
		return p.fstring(p.advance().lit)
	case p.acceptOp("("):
		return p.parens()
	case p.acceptOp("["):
		return p.brackets()
	case p.acceptOp("{"):
		return p.braces()
	case p.peek(tkIdent):
		return &nameExpr{p.advance().lit}
	default:
		if p.peek(tkEOF) || p.atEnd() {
			p.fail("unexpected end of program")
		} else {
			p.fail("invalid syntax near " + p.cur().lit)
		}
		p.advance()
		return &nameExpr{""}
	}
}

func (p *parser) fstring(body string) expr {
	pieces, err := splitF(body)
	if err != nil {
		p.fail(err.Error())
		return &litExpr{strVal("")}
	}
	var parts []fpart
	for _, piece := range pieces {
		part := fpart{lit: piece.lit, conv: piece.conv, spec: piece.spec}
		if piece.expr != "" {
			ex, err := parseExpr(piece.expr)
			if err != nil {
				p.fail(err.Error())
				return &litExpr{strVal("")}
			}
			part.expr = ex
		}
		parts = append(parts, part)
	}
	return &fstringExpr{parts}
}

func parseExpr(src string) (expr, error) {
	toks, err := lexAll(src)
	if err != nil {
		return nil, err
	}
	p := &parser{toks: toks}
	e := p.expr()
	if p.err != nil {
		return nil, p.err
	}
	return e, nil
}

func (p *parser) parens() expr {
	if p.acceptOp(")") {
		return &tupleExpr{}
	}
	e := p.expr()
	if p.kw("for") {
		gens := p.compFors()
		p.expectOp(")")
		return &compExpr{kind: "gen", elt: e, gens: gens}
	}
	if p.acceptOp(",") {
		elts := []expr{e}
		for !p.peekOp(")") && p.err == nil {
			elts = append(elts, p.expr())
			if !p.acceptOp(",") {
				break
			}
		}
		p.expectOp(")")
		return &tupleExpr{elts}
	}
	p.expectOp(")")
	return e
}

func (p *parser) brackets() expr {
	if p.acceptOp("]") {
		return &listExpr{}
	}
	e := p.expr()
	if p.kw("for") {
		gens := p.compFors()
		p.expectOp("]")
		return &compExpr{kind: "list", elt: e, gens: gens}
	}
	elts := []expr{e}
	if p.acceptOp(",") {
		for !p.peekOp("]") && p.err == nil {
			elts = append(elts, p.expr())
			if !p.acceptOp(",") {
				break
			}
		}
	}
	p.expectOp("]")
	return &listExpr{elts}
}

func (p *parser) braces() expr {
	if p.acceptOp("}") {
		return &dictExpr{}
	}
	first := p.expr()
	if p.acceptOp(":") {
		val := p.expr()
		if p.kw("for") {
			gens := p.compFors()
			p.expectOp("}")
			return &compExpr{kind: "dict", elt: val, key: first, gens: gens}
		}
		keys := []expr{first}
		vals := []expr{val}
		for p.acceptOp(",") && !p.peekOp("}") {
			keys = append(keys, p.expr())
			p.expectOp(":")
			vals = append(vals, p.expr())
		}
		p.expectOp("}")
		return &dictExpr{keys, vals}
	}
	if p.kw("for") {
		gens := p.compFors()
		p.expectOp("}")
		return &compExpr{kind: "set", elt: first, gens: gens}
	}
	elts := []expr{first}
	if p.acceptOp(",") {
		for !p.peekOp("}") && p.err == nil {
			elts = append(elts, p.expr())
			if !p.acceptOp(",") {
				break
			}
		}
	}
	p.expectOp("}")
	return &setExpr{elts}
}

func (p *parser) compFors() []compGen {
	var gens []compGen
	for p.acceptKw("for") {
		target := p.targetList()
		p.expectKw("in")
		iter := p.orExpr()
		var ifs []expr
		for p.acceptKw("if") {
			ifs = append(ifs, p.orExpr())
		}
		gens = append(gens, compGen{target, iter, ifs})
	}
	return gens
}

func (p *parser) subscript() expr {
	var start expr
	if !p.peekOp(":") && !p.peekOp("]") {
		start = p.expr()
	}
	if !p.acceptOp(":") {
		return start
	}
	var stop expr
	if !p.peekOp(":") && !p.peekOp("]") {
		stop = p.expr()
	}
	var step expr
	if p.acceptOp(":") && !p.peekOp("]") {
		step = p.expr()
	}
	return &sliceExpr{start, stop, step}
}

func (p *parser) argList() ([]expr, []kwarg) {
	var args []expr
	var kwargs []kwarg
	if p.peekOp(")") {
		return nil, nil
	}
	for p.err == nil {
		if p.acceptOp("*") || p.acceptOp("**") {
			p.fail("starred arguments are not supported in execute")
			return args, kwargs
		}
		if p.peek(tkIdent) && p.looksKw() {
			name := p.advance().lit
			p.expectOp("=")
			kwargs = append(kwargs, kwarg{name, p.expr()})
		} else {
			if len(kwargs) > 0 {
				p.fail("positional argument follows keyword argument")
				return args, kwargs
			}
			elt := p.expr()
			if p.kw("for") {
				if len(args) > 0 {
					p.fail("Generator expression must be parenthesized")
					return args, kwargs
				}
				args = append(args, &compExpr{kind: "gen", elt: elt, gens: p.compFors()})
				if p.acceptOp(",") && !p.peekOp(")") {
					p.fail("Generator expression must be parenthesized")
				}
				break
			}
			args = append(args, elt)
		}
		if !p.acceptOp(",") {
			break
		}
		if p.peekOp(")") {
			break
		}
	}
	return args, kwargs
}

func (p *parser) looksKw() bool {
	if p.i+1 >= len(p.toks) {
		return false
	}
	return p.toks[p.i+1].k == tkOp && p.toks[p.i+1].lit == "="
}

func (p *parser) params() []param { return p.paramsUntil(")") }

func (p *parser) paramsUntil(end string) []param {
	var ps []param
	if p.peekOp(end) {
		return nil
	}
	for p.err == nil {
		if p.acceptOp("*") || p.acceptOp("**") {
			p.fail("varargs are not supported in execute")
			return ps
		}
		name := p.expectIdent()
		var def expr
		if p.acceptOp("=") {
			def = p.ifExp()
		}
		ps = append(ps, param{name, def})
		if !p.acceptOp(",") {
			break
		}
		if p.peekOp(end) {
			break
		}
	}
	return ps
}

func (p *parser) atEnd() bool {
	return p.peek(tkNL) || p.peek(tkEOF) || p.peek(tkDedent) || p.peekOp(";")
}

func (p *parser) endStmt() {
	if p.accept(tkNL) || p.peek(tkEOF) || p.peek(tkDedent) || p.err != nil {
		return
	}
	if p.acceptOp(";") {
		if p.peek(tkNL) {
			p.advance()
		}
		return
	}
	p.fail("expected newline")
}

func (p *parser) skipNL() {
	for p.accept(tkNL) {
	}
}

func (p *parser) kw(s string) bool {
	return p.peek(tkIdent) && p.cur().lit == s
}

func (p *parser) acceptKw(s string) bool {
	if p.kw(s) {
		p.i++
		return true
	}
	return false
}

func (p *parser) expectKw(s string) {
	if !p.acceptKw(s) {
		p.fail("expected " + s)
	}
}

func (p *parser) expectIdent() string {
	if !p.peek(tkIdent) {
		p.fail("expected name")
		return ""
	}
	return p.advance().lit
}

func (p *parser) peek(k tkind) bool {
	if p.i >= len(p.toks) {
		return k == tkEOF
	}
	return p.toks[p.i].k == k
}

func (p *parser) peekOp(s string) bool {
	return p.peek(tkOp) && p.cur().lit == s
}

func (p *parser) accept(k tkind) bool {
	if p.peek(k) {
		p.i++
		return true
	}
	return false
}

func (p *parser) acceptOp(s string) bool {
	if p.peekOp(s) {
		p.i++
		return true
	}
	return false
}

func (p *parser) expectOp(s string) {
	if !p.acceptOp(s) {
		p.fail("expected " + s)
	}
}

func (p *parser) isAug() bool {
	if !p.peek(tkOp) {
		return false
	}
	switch p.cur().lit {
	case "+=", "-=", "*=", "/=", "//=", "%=", "**=":
		return true
	default:
		return false
	}
}

func (p *parser) cur() token {
	if p.i >= len(p.toks) {
		return token{k: tkEOF}
	}
	return p.toks[p.i]
}

func (p *parser) advance() token {
	t := p.cur()
	if p.i < len(p.toks) {
		p.i++
	}
	return t
}

func (p *parser) fail(msg string) {
	if p.err != nil {
		return
	}
	line := 1
	if p.i < len(p.toks) {
		line = p.toks[p.i].line
	}
	p.err = fmt.Errorf("line %d: %s", line, msg)
}

func parseNum(lit string) *value {
	clean := strings.ReplaceAll(lit, "_", "")
	if strings.ContainsAny(clean, ".eE") && !strings.HasPrefix(clean, "0x") && !strings.HasPrefix(clean, "0X") {
		f, err := strconv.ParseFloat(clean, 64)
		if err != nil {
			return floatVal(0)
		}
		return floatVal(f)
	}
	base := 10
	switch {
	case strings.HasPrefix(clean, "0x") || strings.HasPrefix(clean, "0X"):
		base = 16
		clean = clean[2:]
	case strings.HasPrefix(clean, "0o") || strings.HasPrefix(clean, "0O"):
		base = 8
		clean = clean[2:]
	case strings.HasPrefix(clean, "0b") || strings.HasPrefix(clean, "0B"):
		base = 2
		clean = clean[2:]
	}
	n, err := strconv.ParseInt(clean, base, 64)
	if err != nil {
		f, ferr := strconv.ParseFloat(clean, 64)
		if ferr != nil {
			return intVal(0)
		}
		return floatVal(f)
	}
	return intVal(n)
}
