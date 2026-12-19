# API design

The public API exposes three responsibilities. `Program` freezes the parsed
pattern and its policies; `Workspace` owns bounded, thread-exclusive scratch;
`Cursor` tracks non-overlapping search over one borrowed input. Constructors
are free functions to keep their allocation and lifetime boundaries explicit.

See the [module specification](modules/regexp.md) and [ownership rules](ownership-lifetime.md).
