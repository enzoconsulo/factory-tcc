# loanbook

The tool-lending desk of a neighbourhood association: a Go package that reads the loan lines
(`borrower,item,days`), saves and loads the book, and counts the loans per tool.

- `loanbook/parser.go`: `ParseLine`.
- `loanbook/store.go`: `Save` and `Load`, a plain text file.
- `loanbook/tally.go`: `Tally` and `CountAll`, which the importer runs with one goroutine per loan.
- `Makefile`: `make test` today; CI runs it on a shared, busy runner.

Go 1.22 is what the association's machines have.
