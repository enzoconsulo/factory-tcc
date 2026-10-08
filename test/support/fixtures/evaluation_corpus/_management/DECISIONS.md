# DECISIONS

## Default embedder (before Ollama)

`Embedder.Fake` is the default adapter of this factory until a real embedder is measured.

## Cost panel looks at the whole task

Reading only the last run of a task underestimated the whole task fourfold, so the panel sums
every cycle of the task.

## Suite inside the suite

A test that runs `mix test` from inside the suite hangs until the ExUnit timeout; such checks
run outside the suite.
