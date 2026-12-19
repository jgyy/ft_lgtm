package main

import "fmt"

func main() {
	var blocks [][]byte
	for i := 1; ; i++ {
		blocks = append(blocks, make([]byte, 1<<20))
		fmt.Printf("holding %d MiB\n", i)
	}
}
