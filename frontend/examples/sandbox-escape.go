package main

import (
	"fmt"
	"net"
	"os"
)

func try(action string, err error) {
	if err != nil {
		fmt.Printf("blocked: %s\n         %v\n", action, err)
	} else {
		fmt.Printf("ALLOWED: %s\n", action)
	}
}

func main() {
	_, err := os.ReadFile("/etc/passwd")
	try("read /etc/passwd", err)

	_, err = os.ReadDir("/")
	try("list /", err)

	err = os.WriteFile("/tmp/escape.txt", []byte("hi"), 0o644)
	try("write /tmp/escape.txt", err)

	_, err = net.Dial("tcp", "1.1.1.1:80")
	try("connect to 1.1.1.1:80", err)

	_, err = net.LookupHost("example.com")
	try("resolve example.com", err)

	fmt.Println("\nenvironment variables visible:", len(os.Environ()))
}
