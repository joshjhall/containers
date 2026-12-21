# Leaked credentials: report them with `dk leaked`

This container runs under drumknott, which can rotate the credentials it holds.
If a credential ends up in your context (a token, API key, password, or private
key), for example in a command's output, a file you read, or a pasted log:

1. **Pipe it to `dk leaked` on stdin.** Never pass it as a command-line
   argument, because argv is visible to every process on the host.

   ```bash
   printf '%s' "$VALUE" | dk leaked
   ```

   If you only have its SHA-256, run `dk leaked --sha256 <hex>` instead.

2. **Tell the user** that a credential leaked and what `dk leaked` reported.

3. **Never repeat the value**, whether in replies, commits, issues, PR
   comments, or memory files.

`dk leaked` exit codes:

| Code | Meaning                                                    |
| ---- | ---------------------------------------------------------- |
| 0    | Matched; rotation requested                                |
| 1    | Not a credential dk holds; tell the user to rotate it      |
| 3    | Matched, but rotation can't be requested; tell the user    |
| 75   | The profile is locked; ask the user to run `dk unlock`     |

This rule is interim (#2011, drumknott#81). It will be replaced by the generated
memory baseline context.
