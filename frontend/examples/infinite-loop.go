package main

import "fmt"

func main() {
	fmt.Println("Counting to infinity...")
	for i := 0; ; i++ {
		if i%20_000_000 == 0 {
			fmt.Println("still counting:", i)
		}
	}
}
