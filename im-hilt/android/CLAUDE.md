# CLAUDE.md — `:im-hilt`

Directory-scoped guidance. Repo-wide rules live in the root `CLAUDE.md`.

## The three structural rules

1. **No transport dependency.** This module must not import
   `io.sanato.appkit.im.transport.*`, `okhttp3.*` or `com.google.firebase.*`. The
   host picks a transport with one `@Binds`. Doing it here would force every
   consumer onto that carrier's dependency graph.
2. **No `:core-auth` dependency.** The `SessionScopedStore` binding belongs in
   `:app`, next to `:core-auth`, so the IM modules never form a three-way bridge
   (architecture doc §9.2). `ImError.toAppError()` is the one direction of the
   error bridge — never add `AppError` → `ImError`.
3. **Defaults are honest, not clever.** `InMemoryImStore` is the default because it
   is correct-but-not-persistent; the README says "my messages vanish after
   restart" out loud. If you swap it for something persistent, `@Binds` a host
   implementation instead of editing `ImModule`.

## Sign-out ordering (do not reorder)

`ImSessionCoordinator.drainAndClear()` is `epoch++ → transport.close() +
cancelChildren → sessions.invalidate() (destroy DSK/LSK) → store.clear()` under a
`Mutex`. The ordering exists because a previous revision cleared the store while a
request was in flight and wrote user A's message into user B's fresh database.
`close()` and `drainAndClear()` must never block the main thread — no
`runBlocking` around `store.clear()`.

## Test bar

`./gradlew :im-hilt:test :im-hilt:apiCheck`. Hilt wiring is checked by the demo
app compiling against this module; the module itself has no independent runtime
behaviour, so its tests are contract tests over the provided instances.
