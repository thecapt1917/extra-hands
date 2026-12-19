package codemode

import "testing"

func TestLanguageSemantics(t *testing.T) {
	cases := []struct {
		code string
		want string
	}{
		{"return [i*i for i in range(5) if i % 2 == 0]", "[0, 4, 16]"},
		{"return {k: k*k for k in range(3)}", "{0: 0, 1: 1, 2: 4}"},
		{"return sorted({i for i in range(4) if i})", "[1, 2, 3]"},
		{"xs = []\nfor i in range(3):\n    xs.append(i)\nreturn xs", "[0, 1, 2]"},
		{"total = 0\nfor a, b in zip([1, 2], [10, 20]):\n    total += a + b\nreturn total", "33"},
		{"try:\n    x = 1 / 0\nexcept ZeroDivisionError:\n    x = 'z'\nreturn x", "'z'"},
		{"try:\n    x = int('nope')\nexcept ValueError as err:\n    x = str(err)\nelse:\n    x = 'ok'\nreturn x", `"invalid literal for int() with base 10: 'nope'"`},
		{"hit = ''\ntry:\n    hit += 't'\nfinally:\n    hit += 'f'\nreturn hit", "'tf'"},
		{"return f'n={1 + 2}'", "'n=3'"},
		{"return f'{\"ab\"!r}'", `"'ab'"`},
		{"return f'{{ok}} {2 * 3}'", "'{ok} 6'"},
		{"return sum(i for i in range(4))", "6"},
		{"return sorted([3, 1, 2], reverse=True)", "[3, 2, 1]"},
		{"return sorted(['bb', 'a', 'ccc'], key=lambda s: len(s))", "['a', 'bb', 'ccc']"},
		{"return list(enumerate(['a', 'b']))", "[(0, 'a'), (1, 'b')]"},
		{"return [a + b for a, b in zip('ab', 'cd')]", "['ac', 'bd']"},
		{"return list(map(lambda n: n * 2, range(3)))", "[0, 2, 4]"},
		{"return list(filter(None, [0, 1, '', 'x']))", "[1, 'x']"},
		{"return [abs(n) for n in (-2, 3)]", "[2, 3]"},
		{"return (min(3, 1, 2), max([4, 9, 1]))", "(1, 9)"},
		{"return (divmod(7, 3), pow(2, 5), round(1.25, 1))", "((2, 1), 32, 1.2)"},
		{"return (round(5), round(5, 2), round(125, -1))", "(5, 5, 120)"},
		{"await sleep(0)\nreturn 1", "1"},
		{"return (chr(65), ord('B'), isinstance(True, int))", "('A', 66, True)"},
		{"return 'abcdef'[1:4] + '|' + 'abcdef'[::-1]", "'bcd|fedcba'"},
		{"return {'a': 1, 'b': 2}.get('c', 0)", "0"},
		{"found = re.search(r'(\\d+)', 'id 42')\nreturn found.group(1)", "'42'"},
		{"return re.sub(r'a+', 'b', 'caaad')", "'cbd'"},
		{"return re.escape('a.b')", `'a\\.b'`},
		{"def double(n):\n    return n * 2\nreturn [double(i) for i in range(3)]", "[0, 2, 4]"},
		{"async def add(n):\n    return n + 1\nreturn await add(4)", "5"},
		{"return json.loads(json.dumps({'ok': True, 'n': [1, 2]}))", "{'ok': True, 'n': [1, 2]}"},
		{"words = 'a b'.split()\nreturn ' '.join(words).upper()", "'A B'"},
		{"xs = [1, 2, 3]\nxs[0] = 9\nreturn xs", "[9, 2, 3]"},
		{"n = 0\nwhile n < 3:\n    n += 1\nreturn n", "3"},
		{"seen = []\nfor i in range(4):\n    if i == 2:\n        break\n    seen.append(i)\nreturn seen", "[0, 1]"},
		{"return (1 < 2 < 3, not 0, None is None, 'a' in 'cat')", "(True, True, True, True)"},
		{"return [(x, y) for x in range(2) for y in range(2)]", "[(0, 0), (0, 1), (1, 0), (1, 1)]"},
		{"return (lambda x: x + 1)(4)", "5"},
		{"n = 0\nfor i in range(3):\n    if i == 1:\n        continue\n    n += i\nreturn n", "2"},
	}
	for _, tc := range cases {
		got, err := execRepr(tc.code)
		if err != nil {
			t.Fatalf("Go failed for %q: %v\nwant repr: %s", tc.code, err, tc.want)
		}
		if got != tc.want {
			t.Fatalf("snippet mismatch\ncode:\n%s\nwant: %s\ngot:  %s", tc.code, tc.want, got)
		}
	}
}

func execRepr(code string) (string, error) {
	if err := Validate(code); err != nil {
		return "", err
	}
	body, err := parse(code)
	if err != nil {
		return "", err
	}
	result, err := evalProgram(body, host{})
	if err != nil {
		return "", err
	}
	if result == nil {
		return "None", nil
	}
	return result.Repr(), nil
}
