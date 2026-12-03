# PROGRESS

## First memory measurement

There is no real corpus on this machine yet: the first measurement ran with zero indexed
chunks of history.

## Null ids on insert

Every project `insert` hit a null id because the TEST database
was stale: its migrations were behind. `MIX_ENV=test mix ecto.migrate` fixed it.

## CRLF

The CRLF only existed in the copy of the repository on this machine (autocrlf), not in git.

## Milestone probe

The probe used a one-line prompt because multi-line broke the `.bat` wrapper of the CLI.
