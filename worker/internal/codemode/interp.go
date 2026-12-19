package codemode

import (
	"fmt"
	"strings"
)

// Validate rejects imports, dunder names, and private attributes before execution.
// The messages match the Python worker.
func Validate(code string) error {
	return validateSource(code, 0)
}

func validateSource(code string, depth int) error {
	if depth > 8 {
		return fmt.Errorf("f-string expression is too deeply nested")
	}
	toks, err := lexAll(code)
	if err != nil {
		return err
	}
	for i, tok := range toks {
		if tok.k == tkFStr {
			exprs, err := fstringExprs(tok.lit)
			if err != nil {
				return err
			}
			for _, expr := range exprs {
				if err := validateSource(expr, depth+1); err != nil {
					return err
				}
			}
		}
		if tok.k != tkIdent {
			continue
		}
		if tok.lit == "import" {
			return fmt.Errorf("imports are not allowed in execute; use tools.*, json, or re instead")
		}
		if tok.lit == "from" {
			for j := i + 1; j < len(toks); j++ {
				if toks[j].k == tkNL || toks[j].k == tkIndent || toks[j].k == tkDedent {
					continue
				}
				if toks[j].k == tkIdent && toks[j].lit == "import" {
					return fmt.Errorf("imports are not allowed in execute; use tools.*, json, or re instead")
				}
				break
			}
		}
		if strings.HasPrefix(tok.lit, "_") && i > 0 && toks[i-1].k == tkOp && toks[i-1].lit == "." {
			return fmt.Errorf("access to private attribute '%s' is not allowed in execute", tok.lit)
		}
		if strings.HasPrefix(tok.lit, "__") {
			if i > 0 && toks[i-1].k == tkIdent && toks[i-1].lit == "def" {
				return fmt.Errorf("dunder function name '%s' is not allowed in execute", tok.lit)
			}
			if i > 0 && toks[i-1].k == tkIdent && toks[i-1].lit == "class" {
				return fmt.Errorf("dunder class name '%s' is not allowed in execute", tok.lit)
			}
			return fmt.Errorf("access to dunder name '%s' is not allowed in execute", tok.lit)
		}
	}
	return nil
}

// Exec runs a restricted Python body. call handles await tools.*.
func Exec(code string, call func(name string, args map[string]any) (map[string]any, error)) (any, error) {
	return ExecLogged(code, call, nil)
}

// ExecLogged is Exec plus the print() log hook used by the worker.
func ExecLogged(code string, call func(name string, args map[string]any) (map[string]any, error), log func(string)) (any, error) {
	return ExecWithHost(code, call, nil, log)
}

// ExecWithHost runs a restricted Python body with tool, session memory, and log hooks.
func ExecWithHost(
	code string,
	call func(name string, args map[string]any) (map[string]any, error),
	mem func(op, key, rawJSON string) (string, bool, error),
	log func(string),
) (any, error) {
	if err := Validate(code); err != nil {
		return nil, err
	}
	body, err := parse(code)
	if err != nil {
		return nil, err
	}
	result, err := evalProgram(body, host{call: call, mem: mem, log: log})
	if err != nil {
		return nil, err
	}
	if result == nil {
		return nil, nil
	}
	// The worker JSON-encodes the result. Dict keys that are not strings fail there.
	if _, err := dumpJSON(result); err != nil {
		return nil, err
	}
	return result.goValue(), nil
}
