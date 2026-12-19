package main

import "fmt"

type Account struct {
	Owner   string
	Balance int
}

func main() {
	accounts := map[string]*Account{
		"alice": {"Alice", 120},
		"bob":   {"Bob", 80},
	}
	for _, name := range []string{"alice", "bob", "carol"} {
		fmt.Printf("%s has %d coins\n", name, accounts[name].Balance)
	}
}
