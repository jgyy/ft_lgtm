package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"mime/multipart"
	"net/http"
)

func upload(ctx context.Context, api, code, output string, lim limits) (string, error) {
	var body bytes.Buffer
	form := multipart.NewWriter(&body)
	for _, file := range []struct{ name, content string }{{"main.go", code}, {"output.txt", output}} {
		part, err := form.CreateFormFile("file", file.name)
		if err != nil {
			return "", err
		}
		io.WriteString(part, file.content)
	}
	if err := form.Close(); err != nil {
		return "", err
	}

	ctx, cancel := context.WithTimeout(ctx, lim.Upload)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost,
		api+"/api/v0/add?wrap-with-directory=true&cid-version=1", &body)
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", form.FormDataContentType())
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		reason, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<10))
		return "", fmt.Errorf("ipfs add: %s: %s", resp.Status, bytes.TrimSpace(reason))
	}

	entries := json.NewDecoder(resp.Body)
	for {
		var entry struct{ Name, Hash string }
		if err := entries.Decode(&entry); err != nil {
			if reason := resp.Trailer.Get("X-Stream-Error"); reason != "" {
				return "", fmt.Errorf("ipfs add: %s", reason)
			}
			return "", fmt.Errorf("ipfs add: the reply names no directory: %w", err)
		}
		if entry.Name == "" && entry.Hash != "" {
			return entry.Hash, nil
		}
	}
}
