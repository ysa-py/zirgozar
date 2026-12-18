// SPDX-License-Identifier: AGPL-3.0-or-later
package main

import (
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
)

// doFormRequest is the single OAuth/device-flow transport boundary. When
// paths are configured, every form exchange (device start, device poll,
// refresh) uses the same explicit paths, probes and failover rules as the REST
// API client. An injected test client is honoured only by unit tests.
func doFormRequest(paths *pathManager, client *http.Client, endpoint string, values url.Values, attempts int) (int, []byte, error) {
	if client != nil {
		return formRequest(client, endpoint, url.Values(values))
	}
	encoded := values.Encode()
	if paths == nil {
		return formRequest(&http.Client{Timeout: 20 * time.Second}, endpoint, values)
	}
	if attempts < 1 {
		attempts = 1
	}
	var lastErr error
	for attempt := 1; attempt <= attempts; attempt++ {
		pc, name, _, perr := paths.SelectClient(time.Now())
		if perr != nil {
			return 0, nil, perr
		}
		req, err := http.NewRequest(http.MethodPost, endpoint, strings.NewReader(encoded))
		if err != nil {
			return 0, nil, err
		}
		req.Header.Set("Accept", "application/json")
		req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
		req.Header.Set("User-Agent", userAgent)
		started := time.Now()
		resp, err := pc.Do(req)
		elapsed := time.Since(started)
		if err != nil {
			paths.Record(name, err, elapsed, 0)
			lastErr = err
			if attempt < attempts {
				continue
			}
			return 0, nil, lastErr
		}
		data, readErr := io.ReadAll(io.LimitReader(resp.Body, 1024*1024))
		_ = resp.Body.Close()
		if readErr != nil {
			paths.Record(name, readErr, elapsed, 0)
			lastErr = readErr
			if attempt < attempts {
				continue
			}
			return 0, nil, lastErr
		}
		paths.Record(name, nil, elapsed, resp.StatusCode)
		return resp.StatusCode, data, nil
	}
	if lastErr == nil {
		lastErr = fmt.Errorf("GitHub form request failed")
	}
	return 0, nil, lastErr
}
