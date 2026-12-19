package codemode

import (
	"fmt"
	"strings"
)

type tkind int

const (
	tkEOF tkind = iota
	tkNL
	tkIndent
	tkDedent
	tkIdent
	tkNum
	tkStr
	tkFStr
	tkOp
)

type token struct {
	k    tkind
	lit  string
	line int
}

type lexer struct {
	src       string
	i         int
	line      int
	lineStart bool
	indents   []int
	queue     []token
	paren     int
	err       error
}

func lexAll(src string) ([]token, error) {
	l := &lexer{src: src, line: 1, lineStart: true, indents: []int{0}}
	var out []token
	for {
		t := l.next()
		if l.err != nil {
			return nil, l.err
		}
		out = append(out, t)
		if t.k == tkEOF {
			return out, nil
		}
		if len(out) > 100000 {
			return nil, fmt.Errorf("program is too large")
		}
	}
}

func (l *lexer) next() token {
	if len(l.queue) > 0 {
		t := l.queue[0]
		l.queue = l.queue[1:]
		return t
	}
	if l.err != nil {
		return token{k: tkEOF, line: l.line}
	}
	for {
		if l.i >= len(l.src) {
			for len(l.indents) > 1 {
				l.indents = l.indents[:len(l.indents)-1]
				l.queue = append(l.queue, token{k: tkDedent, line: l.line})
			}
			if len(l.queue) > 0 {
				t := l.queue[0]
				l.queue = l.queue[1:]
				l.queue = append(l.queue, token{k: tkEOF, line: l.line})
				return t
			}
			return token{k: tkEOF, line: l.line}
		}
		if l.lineStart && l.paren == 0 {
			l.lineStart = false
			col, blank := l.measureIndent()
			if blank {
				continue
			}
			if err := l.queueIndent(col); err != nil {
				l.err = err
				return token{k: tkEOF, line: l.line}
			}
			if len(l.queue) > 0 {
				t := l.queue[0]
				l.queue = l.queue[1:]
				return t
			}
		}
		l.skipSpaces()
		if l.i >= len(l.src) {
			continue
		}
		c := l.src[l.i]
		if c == '#' {
			for l.i < len(l.src) && l.src[l.i] != '\n' {
				l.i++
			}
			continue
		}
		if c == '\\' && l.i+1 < len(l.src) && (l.src[l.i+1] == '\n' || l.src[l.i+1] == '\r') {
			l.i++
			if l.src[l.i] == '\r' {
				l.i++
			}
			if l.i < len(l.src) && l.src[l.i] == '\n' {
				l.i++
				l.line++
			}
			continue
		}
		if c == '\r' {
			l.i++
			continue
		}
		if c == '\n' {
			l.i++
			l.line++
			if l.paren == 0 {
				l.lineStart = true
				return token{k: tkNL, line: l.line - 1}
			}
			continue
		}
		return l.readToken()
	}
}

func (l *lexer) measureIndent() (int, bool) {
	col := 0
	j := l.i
	for j < len(l.src) {
		switch l.src[j] {
		case ' ':
			col++
			j++
		case '\t':
			col += 8 - (col % 8)
			j++
		default:
			goto done
		}
	}
done:
	if j >= len(l.src) || l.src[j] == '\n' || l.src[j] == '\r' || l.src[j] == '#' {
		for j < len(l.src) && l.src[j] != '\n' {
			j++
		}
		if j < len(l.src) && l.src[j] == '\n' {
			j++
			l.line++
		}
		l.i = j
		return 0, true
	}
	l.i = j
	return col, false
}

func (l *lexer) queueIndent(col int) error {
	top := l.indents[len(l.indents)-1]
	if col == top {
		return nil
	}
	if col > top {
		l.indents = append(l.indents, col)
		l.queue = append(l.queue, token{k: tkIndent, line: l.line})
		return nil
	}
	for col < l.indents[len(l.indents)-1] {
		l.indents = l.indents[:len(l.indents)-1]
		l.queue = append(l.queue, token{k: tkDedent, line: l.line})
	}
	if col != l.indents[len(l.indents)-1] {
		return fmt.Errorf("inconsistent indent")
	}
	return nil
}

func (l *lexer) skipSpaces() {
	for l.i < len(l.src) {
		c := l.src[l.i]
		if c == ' ' || c == '\t' || c == '\f' {
			l.i++
			continue
		}
		return
	}
}

func (l *lexer) readToken() token {
	line := l.line
	c := l.src[l.i]
	if isIdentStart(c) {
		start := l.i
		l.i++
		for l.i < len(l.src) && isIdentCont(l.src[l.i]) {
			l.i++
		}
		word := l.src[start:l.i]
		if l.i < len(l.src) && (l.src[l.i] == '\'' || l.src[l.i] == '"') {
			if raw, fstr, ok := stringPrefix(word); ok {
				return l.readString(raw, fstr, line)
			}
		}
		return token{k: tkIdent, lit: word, line: line}
	}
	if c == '\'' || c == '"' {
		return l.readString(false, false, line)
	}
	if c == '.' && l.i+1 < len(l.src) && isDigit(l.src[l.i+1]) {
		return l.readNumber(line)
	}
	if isDigit(c) {
		return l.readNumber(line)
	}
	// Longest operator first.
	ops := []string{
		"**=", "//=", "<<=", ">>=", "**", "//", "<<", ">>", "==", "!=", "<=", ">=",
		"+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "->", ":=",
	}
	for _, op := range ops {
		if strings.HasPrefix(l.src[l.i:], op) {
			l.i += len(op)
			return token{k: tkOp, lit: op, line: line}
		}
	}
	l.i++
	switch c {
	case '(', '[', '{':
		l.paren++
	case ')', ']', '}':
		if l.paren > 0 {
			l.paren--
		}
	}
	return token{k: tkOp, lit: string(c), line: line}
}

func (l *lexer) readNumber(line int) token {
	start := l.i
	if l.src[l.i] == '.' {
		l.i++
		for l.i < len(l.src) && isDigit(l.src[l.i]) {
			l.i++
		}
		return token{k: tkNum, lit: l.src[start:l.i], line: line}
	}
	if l.src[l.i] == '0' && l.i+1 < len(l.src) {
		switch l.src[l.i+1] {
		case 'x', 'X', 'o', 'O', 'b', 'B':
			l.i += 2
			for l.i < len(l.src) && (isHex(l.src[l.i]) || l.src[l.i] == '_') {
				l.i++
			}
			return token{k: tkNum, lit: l.src[start:l.i], line: line}
		}
	}
	for l.i < len(l.src) && (isDigit(l.src[l.i]) || l.src[l.i] == '_') {
		l.i++
	}
	if l.i < len(l.src) && l.src[l.i] == '.' && (l.i+1 >= len(l.src) || l.src[l.i+1] != '.') {
		if l.i+1 >= len(l.src) || !isIdentStart(l.src[l.i+1]) {
			l.i++
			for l.i < len(l.src) && (isDigit(l.src[l.i]) || l.src[l.i] == '_') {
				l.i++
			}
		}
	}
	if l.i < len(l.src) && (l.src[l.i] == 'e' || l.src[l.i] == 'E') {
		l.i++
		if l.i < len(l.src) && (l.src[l.i] == '+' || l.src[l.i] == '-') {
			l.i++
		}
		for l.i < len(l.src) && (isDigit(l.src[l.i]) || l.src[l.i] == '_') {
			l.i++
		}
	}
	return token{k: tkNum, lit: l.src[start:l.i], line: line}
}

func (l *lexer) readString(raw, fstr bool, line int) token {
	q := l.src[l.i]
	endLen := 1
	if strings.HasPrefix(l.src[l.i:], strings.Repeat(string(q), 3)) {
		endLen = 3
	}
	l.i += endLen
	var b strings.Builder
	depth := 0
	for l.i < len(l.src) {
		if depth == 0 && strings.HasPrefix(l.src[l.i:], strings.Repeat(string(q), endLen)) {
			l.i += endLen
			if fstr {
				return token{k: tkFStr, lit: b.String(), line: line}
			}
			return token{k: tkStr, lit: b.String(), line: line}
		}
		c := l.src[l.i]
		if fstr && depth == 0 && c == '{' {
			if l.i+1 < len(l.src) && l.src[l.i+1] == '{' {
				b.WriteString("{{")
				l.i += 2
				continue
			}
			b.WriteByte('{')
			depth = 1
			l.i++
			continue
		}
		if fstr && depth == 0 && c == '}' {
			if l.i+1 < len(l.src) && l.src[l.i+1] == '}' {
				b.WriteString("}}")
				l.i += 2
				continue
			}
			l.err = fmt.Errorf("f-string: single '}' is not allowed")
			return token{k: tkEOF, line: line}
		}
		if fstr && depth > 0 {
			if c == '\'' || c == '"' {
				b.WriteByte(c)
				l.i++
				l.copyInnerString(&b, c)
				continue
			}
			if c == '{' {
				depth++
			} else if c == '}' {
				depth--
			}
			if c == '\n' {
				l.line++
			}
			b.WriteByte(c)
			l.i++
			continue
		}
		if c == '\\' && !raw {
			l.i++
			if l.i >= len(l.src) {
				break
			}
			esc := l.src[l.i]
			l.i++
			switch esc {
			case 'n':
				b.WriteByte('\n')
			case 't':
				b.WriteByte('\t')
			case 'r':
				b.WriteByte('\r')
			case '\\', '\'', '"':
				b.WriteByte(esc)
			case 'a':
				b.WriteByte('\a')
			case 'b':
				b.WriteByte('\b')
			case 'f':
				b.WriteByte('\f')
			case 'v':
				b.WriteByte('\v')
			case '\n':
				l.line++
			case '\r':
				if l.i < len(l.src) && l.src[l.i] == '\n' {
					l.i++
				}
				l.line++
			case 'x':
				b.WriteByte(l.readHex(2))
			case 'u':
				r := rune(l.readHex(4))
				b.WriteRune(r)
			case 'U':
				r := rune(l.readHex(8))
				b.WriteRune(r)
			default:
				b.WriteByte(esc)
			}
			continue
		}
		if c == '\n' {
			l.line++
		}
		b.WriteByte(c)
		l.i++
	}
	l.err = fmt.Errorf("unterminated string")
	return token{k: tkEOF, line: line}
}

func (l *lexer) copyInnerString(b *strings.Builder, q byte) {
	for l.i < len(l.src) {
		c := l.src[l.i]
		b.WriteByte(c)
		l.i++
		if c == '\\' && l.i < len(l.src) {
			b.WriteByte(l.src[l.i])
			l.i++
			continue
		}
		if c == q {
			return
		}
		if c == '\n' {
			l.line++
		}
	}
}

func (l *lexer) readHex(n int) byte {
	var v int
	for i := 0; i < n && l.i < len(l.src) && isHex(l.src[l.i]); i++ {
		v = v<<4 | hexVal(l.src[l.i])
		l.i++
	}
	return byte(v)
}

func stringPrefix(word string) (raw, fstr, ok bool) {
	switch strings.ToLower(word) {
	case "r", "u", "f", "fr", "rf", "b", "br", "rb":
		low := strings.ToLower(word)
		return strings.Contains(low, "r"), strings.Contains(low, "f"), true
	default:
		return false, false, false
	}
}

func isIdentStart(c byte) bool {
	return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c >= 0x80
}

func isIdentCont(c byte) bool {
	return isIdentStart(c) || isDigit(c)
}

func isDigit(c byte) bool { return c >= '0' && c <= '9' }
func isHex(c byte) bool {
	return isDigit(c) || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
}
func hexVal(c byte) int {
	switch {
	case c >= '0' && c <= '9':
		return int(c - '0')
	case c >= 'a' && c <= 'f':
		return int(c-'a') + 10
	default:
		return int(c-'A') + 10
	}
}

// fstringExprs returns expression sources inside an f-string body so Validate
// can see names that a raw string scan would hide.
func fstringExprs(body string) ([]string, error) {
	parts, err := splitF(body)
	if err != nil {
		return nil, err
	}
	var out []string
	for _, p := range parts {
		if p.expr != "" {
			out = append(out, p.expr)
		}
	}
	return out, nil
}

type fpiece struct {
	lit  string
	expr string
	conv string
	spec string
}

func splitF(body string) ([]fpiece, error) {
	var parts []fpiece
	var lit strings.Builder
	flush := func() {
		if lit.Len() == 0 {
			return
		}
		parts = append(parts, fpiece{lit: lit.String()})
		lit.Reset()
	}
	for i := 0; i < len(body); {
		if body[i] == '{' && i+1 < len(body) && body[i+1] == '{' {
			lit.WriteByte('{')
			i += 2
			continue
		}
		if body[i] == '}' && i+1 < len(body) && body[i+1] == '}' {
			lit.WriteByte('}')
			i += 2
			continue
		}
		if body[i] != '{' {
			lit.WriteByte(body[i])
			i++
			continue
		}
		flush()
		i++
		expr, conv, spec, next, err := scanFExpr(body, i)
		if err != nil {
			return nil, err
		}
		parts = append(parts, fpiece{expr: expr, conv: conv, spec: spec})
		i = next
	}
	flush()
	return parts, nil
}

func scanFExpr(body string, i int) (expr, conv, spec string, next int, err error) {
	start := i
	depth := 1
	var quote byte
	exprEnd := -1
	for i < len(body) {
		c := body[i]
		if quote != 0 {
			if c == '\\' && i+1 < len(body) {
				i += 2
				continue
			}
			if c == quote {
				quote = 0
			}
			i++
			continue
		}
		if c == '\'' || c == '"' {
			quote = c
			i++
			continue
		}
		if c == '{' {
			depth++
			i++
			continue
		}
		if c == '}' {
			depth--
			i++
			if depth == 0 {
				if exprEnd < 0 {
					exprEnd = i - 1
				}
				expr = strings.TrimSpace(body[start:exprEnd])
				if expr == "" {
					return "", "", "", 0, fmt.Errorf("f-string: empty expression")
				}
				return expr, conv, spec, i, nil
			}
			continue
		}
		// Python 3.10 ends an f-string expression at '!' or ':' and then requires
		// the conversion, the format spec, and '}' with no extra whitespace.
		// ubuntu-22.04's python3 rejects f'{ "ab" !r }' for that reason.
		// '!=' stays inside the expression.
		if depth == 1 && c == '!' && exprEnd < 0 {
			if i+1 < len(body) && body[i+1] == '=' {
				i += 2
				continue
			}
			exprEnd = i
			i++
			if i >= len(body) || (body[i] != 's' && body[i] != 'r' && body[i] != 'a') {
				return "", "", "", 0, fmt.Errorf("f-string: invalid conversion character: expected 's', 'r', or 'a'")
			}
			conv = string(body[i])
			i++
			if i < len(body) && body[i] == ':' {
				c = ':'
			} else if i < len(body) && body[i] == '}' {
				continue
			} else {
				return "", "", "", 0, fmt.Errorf("f-string: expecting '}'")
			}
		}
		if depth == 1 && c == ':' && (exprEnd < 0 || spec == "") {
			if exprEnd < 0 {
				exprEnd = i
			}
			i++
			specStart := i
			for i < len(body) && depth > 0 {
				if quote != 0 {
					i++
					continue
				}
				if body[i] == '{' {
					depth++
				} else if body[i] == '}' {
					depth--
					if depth == 0 {
						break
					}
				}
				i++
			}
			spec = body[specStart:i]
			continue
		}
		i++
	}
	return "", "", "", 0, fmt.Errorf("f-string: expecting '}'")
}
