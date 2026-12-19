package codemode

import (
	"bufio"
	"encoding/json"
	"fmt"
	"os"
	"sync"
	"time"
)

var sendMu sync.Mutex

// RunWorker is the isolated subprocess. It has no access to the server's memory.
func RunWorker() {
	in := bufio.NewReader(os.Stdin)
	line, err := in.ReadBytes('\n')
	if err != nil {
		return
	}
	var init map[string]any
	if json.Unmarshal(line, &init) != nil {
		send(map[string]any{"type": "error", "error": "worker did not receive a run request"})
		return
	}
	code, _ := init["code"].(string)
	toolTimeout := 65 * time.Second
	if raw, ok := init["tool_timeout_ms"].(float64); ok && raw > 0 {
		toolTimeout = time.Duration(raw) * time.Millisecond
	}
	var (
		pendingMu sync.Mutex
		pending   = map[int64]chan map[string]any{}
		closed    bool
		next      int64
	)
	go func() {
		defer func() {
			pendingMu.Lock()
			closed = true
			for id, ch := range pending {
				close(ch)
				delete(pending, id)
			}
			pendingMu.Unlock()
		}()
		for {
			raw, err := in.ReadBytes('\n')
			if err != nil {
				return
			}
			var msg map[string]any
			if json.Unmarshal(raw, &msg) != nil {
				continue
			}
			idVal, ok := msg["id"].(float64)
			if !ok {
				continue
			}
			id := int64(idVal)
			pendingMu.Lock()
			ch := pending[id]
			delete(pending, id)
			pendingMu.Unlock()
			if ch != nil {
				ch <- msg
				close(ch)
			}
		}
	}()
	sendRPC := func(payload map[string]any) (map[string]any, error) {
		pendingMu.Lock()
		if closed {
			pendingMu.Unlock()
			return nil, fmt.Errorf("parent connection closed")
		}
		next++
		id := next
		ch := make(chan map[string]any, 1)
		pending[id] = ch
		pendingMu.Unlock()

		payload["id"] = id
		send(payload)

		timer := time.NewTimer(toolTimeout)
		defer timer.Stop()
		select {
		case msg, ok := <-ch:
			if !ok {
				return nil, fmt.Errorf("parent connection closed")
			}
			return msg, nil
		case <-timer.C:
			pendingMu.Lock()
			delete(pending, id)
			pendingMu.Unlock()
			return nil, fmt.Errorf("tool call timed out")
		}
	}
	result, err := ExecWithHost(code, func(name string, args map[string]any) (map[string]any, error) {
		msg, err := sendRPC(map[string]any{"type": "call", "name": name, "args": args})
		if err != nil {
			return nil, err
		}
		if fatal, _ := msg["fatal"].(bool); fatal {
			return nil, fmt.Errorf("%v", msg["text"])
		}
		text, _ := msg["text"].(string)
		isErr, _ := msg["isError"].(bool)
		return map[string]any{"text": text, "isError": isErr}, nil
	}, func(op, key, rawJSON string) (string, bool, error) {
		msg, err := sendRPC(map[string]any{"type": "mem", "op": op, "key": key, "value": rawJSON})
		if err != nil {
			return "", false, err
		}
		if errText, _ := msg["error"].(string); errText != "" {
			return "", false, fmt.Errorf("%s", errText)
		}
		val, _ := msg["value"].(string)
		found, _ := msg["found"].(bool)
		return val, found, nil
	}, func(line string) {
		send(map[string]any{"type": "log", "line": line})
	})
	if err != nil {
		send(map[string]any{"type": "error", "error": err.Error()})
		return
	}
	send(map[string]any{"type": "done", "result": result})
}

func send(payload map[string]any) {
	raw, err := json.Marshal(payload)
	if err != nil {
		return
	}
	sendMu.Lock()
	defer sendMu.Unlock()
	_, _ = os.Stdout.Write(append(raw, '\n'))
}
