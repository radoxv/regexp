# Ownership and lifetime

`Program` owns all instructions and capture names, independent of the
pattern string. Share only an immutable reference between threads. Join
readers before calling `destroy()`. `Workspace` is single-owner, exclusive
to one thread, and non-reentrant even from a context callback. Do not hold
shallow copies of owning handles. Call `destroy()` on each owner; repeating
it on the same owner is safe.

`Cursor` owns no memory. The original haystack backing address, length and
bytes must remain unchanged until iteration ends. A cursor cannot be used
with another program. `find_next` advances empty matches by one codepoint
or byte and omits an empty match immediately adjoining a previous match.
On error the cursor's position is unchanged; the workspace can be reused.
For the linear iteration bound, use one cursor and workspace as a pair
until iteration ends. Neither `new_cursor` nor successful `find_next`
allocates; context callbacks and error objects have their own lifetimes.
