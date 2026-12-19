package codemode

// Statement and expression nodes for the execute sandbox.
// The grammar is the subset the Python worker accepts and this port implements:
// assignments, if/elif/else, while, for, try/except/else/finally, def, async def,
// await, comprehensions, f-strings, and the safe builtins. class, with, match,
// yield, walrus, and decorators are rejected with an explicit error.

type stmt interface{ isStmt() }

type expr interface{ isExpr() }

type seqStmt struct{ body []stmt }
type passStmt struct{}
type breakStmt struct{}
type contStmt struct{}
type returnStmt struct{ value expr }
type raiseStmt struct{ value expr } // nil means bare raise
type assertStmt struct {
	test expr
	msg  expr
}
type exprStmt struct{ value expr }
type assignStmt struct {
	targets []expr
	value   expr
}
type augStmt struct {
	target expr
	op     string
	value  expr
}
type ifClause struct {
	test expr
	body []stmt
}
type ifStmt struct {
	clauses []ifClause
	orelse  []stmt
}
type whileStmt struct {
	test   expr
	body   []stmt
	orelse []stmt
}
type forStmt struct {
	target expr
	iter   expr
	body   []stmt
	orelse []stmt
}
type handler struct {
	typ  expr // nil means bare except
	name string
	body []stmt
}
type tryStmt struct {
	body     []stmt
	handlers []handler
	orelse   []stmt
	final    []stmt
}
type param struct {
	name string
	def  expr
}
type funcStmt struct {
	name   string
	params []param
	body   []stmt
	async  bool
}

func (*seqStmt) isStmt()    {}
func (*passStmt) isStmt()   {}
func (*breakStmt) isStmt()  {}
func (*contStmt) isStmt()   {}
func (*returnStmt) isStmt() {}
func (*raiseStmt) isStmt()  {}
func (*assertStmt) isStmt() {}
func (*exprStmt) isStmt()   {}
func (*assignStmt) isStmt() {}
func (*augStmt) isStmt()    {}
func (*ifStmt) isStmt()     {}
func (*whileStmt) isStmt()  {}
func (*forStmt) isStmt()    {}
func (*tryStmt) isStmt()    {}
func (*funcStmt) isStmt()   {}

type nameExpr struct{ id string }
type litExpr struct{ v *value }
type unaryExpr struct {
	op string
	x  expr
}
type binExpr struct {
	op   string
	l, r expr
}
type boolExpr struct {
	op   string
	l, r expr
}
type cmpExpr struct {
	left expr
	ops  []string
	rest []expr
}
type kwarg struct {
	name  string
	value expr
}
type callExpr struct {
	fn     expr
	args   []expr
	kwargs []kwarg
}
type attrExpr struct {
	x    expr
	name string
}
type indexExpr struct {
	x     expr
	index expr
}
type sliceExpr struct {
	start expr
	stop  expr
	step  expr
}
type listExpr struct{ elts []expr }
type tupleExpr struct{ elts []expr }
type dictExpr struct {
	keys []expr
	vals []expr
}
type setExpr struct{ elts []expr }
type compGen struct {
	target expr
	iter   expr
	ifs    []expr
}
type compExpr struct {
	kind string // list, set, dict, gen
	elt  expr
	key  expr
	gens []compGen
}
type ifExpr struct {
	body, test, orelse expr
}
type lambdaExpr struct {
	params []param
	body   expr
}
type fpart struct {
	lit  string
	expr expr
	conv string
	spec string
}
type fstringExpr struct{ parts []fpart }
type awaitExpr struct{ x expr }

func (*nameExpr) isExpr()    {}
func (*litExpr) isExpr()     {}
func (*unaryExpr) isExpr()   {}
func (*binExpr) isExpr()     {}
func (*boolExpr) isExpr()    {}
func (*cmpExpr) isExpr()     {}
func (*callExpr) isExpr()    {}
func (*attrExpr) isExpr()    {}
func (*indexExpr) isExpr()   {}
func (*sliceExpr) isExpr()   {}
func (*listExpr) isExpr()    {}
func (*tupleExpr) isExpr()   {}
func (*dictExpr) isExpr()    {}
func (*setExpr) isExpr()     {}
func (*compExpr) isExpr()    {}
func (*ifExpr) isExpr()      {}
func (*lambdaExpr) isExpr()  {}
func (*fstringExpr) isExpr() {}
func (*awaitExpr) isExpr()   {}
