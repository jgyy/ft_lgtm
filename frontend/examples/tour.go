package main

import (
	"fmt"
	"sort"
	"strings"
	"time"
)

type Shape interface {
	Area() float64
}

type Rect struct{ Width, Height float64 }

type Circle struct{ Radius float64 }

func (r Rect) Area() float64   { return r.Width * r.Height }
func (c Circle) Area() float64 { return 3.14159 * c.Radius * c.Radius }

func Sum[T int | float64](values ...T) T {
	var total T
	for _, v := range values {
		total += v
	}
	return total
}

func generate(out chan<- int) {
	for i := 2; ; i++ {
		out <- i
	}
}

func filter(in <-chan int, out chan<- int, prime int) {
	for n := range in {
		if n%prime != 0 {
			out <- n
		}
	}
}

func main() {
	fmt.Println("Hello, world!")
	start := time.Now()

	numbers := make(chan int)
	go generate(numbers)
	var primes []int
	for range 10 {
		prime := <-numbers
		primes = append(primes, prime)
		next := make(chan int)
		go filter(numbers, next, prime)
		numbers = next
	}
	fmt.Printf("\nFirst 10 primes, sieved by %d goroutines: %v\n", len(primes)+1, primes)
	fmt.Println("Their sum, from a generic function:", Sum(primes...))

	shapes := []Shape{Rect{3, 4}, Circle{1.5}, Rect{2, 2}}
	sort.Slice(shapes, func(i, j int) bool { return shapes[i].Area() < shapes[j].Area() })
	fmt.Println("\nShapes, sorted by area through an interface:")
	for _, s := range shapes {
		fmt.Printf("  %-12T %-9s area %6.2f\n", s, fmt.Sprint(s), s.Area())
	}

	counts := map[string]int{}
	for _, word := range strings.Fields("the quick brown fox jumps over the lazy dog and the cat") {
		counts[word]++
	}
	fmt.Println("\nWord counts:", counts)
	fmt.Println("\nDone in", time.Since(start).Round(time.Microsecond))
}
