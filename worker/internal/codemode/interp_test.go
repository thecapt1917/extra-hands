package codemode

import (
	"strings"
	"testing"
)

func TestValidateBlocksImportsAndPrivateNames(t *testing.T) {
	for _, code := range []string{
		"import os\nreturn os.name",
		"return __import__('os').name",
		"return tools.read_file.__closure__",
		"return tools._runtime",
		"return (1).__class__",
	} {
		if err := Validate(code); err == nil {
			t.Fatalf("expected rejection for %q", code)
		}
	}
	if err := Validate("return json.loads(json.dumps({'ok': True}))"); err != nil {
		t.Fatal(err)
	}
}

func TestExecJSONRoundTrip(t *testing.T) {
	got, err := Exec("return json.loads(json.dumps({'ok': True}))", func(string, map[string]any) (map[string]any, error) {
		t.Fatal("no tool call expected")
		return nil, nil
	})
	if err != nil {
		t.Fatal(err)
	}
	obj, ok := got.(map[string]any)
	if !ok || obj["ok"] != true {
		t.Fatalf("got %#v", got)
	}
}

func TestFStringConversionMatchesCPython310(t *testing.T) {
	// ubuntu-22.04's python3 is 3.10. It rejects whitespace between a conversion
	// flag and the closing brace: f'{ "ab" !r }' is "f-string: expecting '}'".
	// Python 3.12 accepts that form. CI runs the parity test on 3.10.
	for _, code := range []string{
		`return f'{ "ab" !r }'`,
		`return f'{x!r }'`,
		`return f'{x !r }'`,
	} {
		if _, err := execRepr(code); err == nil || !strings.Contains(err.Error(), "f-string: expecting '}'") {
			t.Fatalf("%q: got %v", code, err)
		}
	}
	got, err := execRepr(`return f'{"ab"!r}'`)
	if err != nil || got != `"'ab'"` {
		t.Fatalf("tight conversion: %v %q", err, got)
	}
	got, err = execRepr(`return f'{1!=2}'`)
	if err != nil || got != "'True'" {
		t.Fatalf("!= inside f-string: %v %q", err, got)
	}
}

func TestPrintSendsALogLine(t *testing.T) {
	var lines []string
	got, err := ExecLogged("print('hi', 1)\nreturn 2\n", func(string, map[string]any) (map[string]any, error) {
		t.Fatal("no tool call expected")
		return nil, nil
	}, func(line string) { lines = append(lines, line) })
	if err != nil {
		t.Fatal(err)
	}
	if got != 2 || len(lines) != 1 || lines[0] != "hi 1" {
		t.Fatalf("got %#v logs %#v", got, lines)
	}
}

func TestExecAwaitsTools(t *testing.T) {
	got, err := Exec("found = await tools.read_file({'Path': '/tmp/a'})\nreturn found['text']\n", func(name string, args map[string]any) (map[string]any, error) {
		if name != "read_file" || args["Path"] != "/tmp/a" {
			t.Fatalf("call %s %#v", name, args)
		}
		return map[string]any{"text": "hello", "isError": false}, nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if got != "hello" {
		t.Fatalf("got %#v", got)
	}
}
