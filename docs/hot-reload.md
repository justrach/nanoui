# Hot reloading

Edit an app's code, save, and the running app shows the change: the same
process, the same windows, the same state. macOS on Apple silicon; elsewhere
the flag is accepted and does nothing.

```sh
zig build                                          # the app
zig build hot --watch                              # its code as an object, again on every save
zig-out/bin/counter --nanoui-hot=zig-out/hot/counter.o   # in another terminal
```

```
nanoui: hot reloading from zig-out/hot/counter.o
nanoui: hot reload 1 in 63 ms: 1 views on new code
```

Every example has such a step, `hot-<example>` (`hot` is the counter's). The
gallery, with its pages in a dozen files:

```sh
zig build hot-gallery --watch
zig-out/bin/gallery --nanoui-hot=zig-out/hot/gallery.o
```

The app may be started before the object, or its folder, has ever been
built: the first one that appears is loaded. The same after the folder is
deleted while the app runs: the next build's object is loaded.

An app needs no code for it. Its build gets one step:

```zig
const nanoui = @import("nanoui");   // build.zig's own import of the package

const hot = nanoui.hot.object(b, exe);   // once exe has all its imports
b.step("hot", "Build the object the app hot reloads from").dependOn(&hot.step);
```

`NANOUI_HOT=PATH` in the environment does what `--nanoui-hot=PATH` does, for
an app that reads its own command line and refuses flags it does not know.

## Without a window

With `--nanoui-snapshot` the PNG follows the code: it is written once the
view has settled and again after every reload, until `--nanoui-wait` is over.
The app runs hidden meanwhile, its event loop going.

```sh
zig-out/bin/counter --nanoui-hot=zig-out/hot/counter.o --nanoui-snapshot=/tmp/c.png --nanoui-wait=3600
```

## How it works

`hot.object` compiles the program's own root module a second time, as a
relocatable object (`<prefix>/hot/<name>.o`): the same modules, so the same
functions and variables under the same names, without what the program links
(C sources, libraries: the program has those already).

The running app watches that file (libdispatch, no polling). When it
changes, `src/hot/link.zig` links the object into the process:

- **Code and constants are new.** They are copied into fresh memory near the
  program, and every reference in them is resolved there.
- **Variables are the program's own.** A global or a thread-local in the
  object is not loaded: its name is looked up in the running program's
  symbol table, and the new code uses the variable the old code uses. That
  is what keeps the state. A variable the program never had (one the edit
  added) is the object's, and later reloads share it.
- **What the object does not define is the program's**: nanoui's runtime,
  C libraries, system frameworks (`dlsym`).

Nothing already loaded is unmapped, so code that is running on any thread
keeps running. Each window's `ui.View` is then pointed at the newest
function of the same name as the one it was made from and drawn again; a
view is built from its root on every frame, so everything it calls is the
new code from that frame on. A window opened after a reload, by code from
before it, starts on the newest code too.

### Only what changed

The first reload loads all of the code the object has. Each one after it
loads only what changed since (`src/hot/atoms.zig`, `src/hot/reloader.zig`):

- **The object is cut into atoms**, each function and constant from its
  symbol to the next, and each gets a fingerprint: its bytes, less the zeros
  at its end, and every reference in it by what it refers to (a name, or for
  an anonymous constant its own fingerprint), never by where that is.
- **An atom whose fingerprint is what it was is not loaded again.** New
  code refers to the copy already loaded.
- **The copy of a function that changed is sent on to the new one**: its
  first instruction becomes a branch to the new version, through a 16-byte
  island beside it when that is further than a branch reaches. Code that
  calls the old copy, and code running in it, goes on; the next call is the
  new version's. So a function that only calls one that changed stays as
  it is.
- **A constant cannot be sent on**, so what refers to one that changed is
  loaded again too.

An object a compiler keeps up to date lists every earlier version of each
function it rewrote, under the same name, before the newest; what the
program reaches from its roots (its variables, what it exports, the last
symbol of each name) is all that is looked at. Zig names anonymous
constants and the instances of generic functions by numbers another
compilation gives to something else, so those are known by their
fingerprint rather than their name.

The program itself is never used this way: it is a compilation of its own,
and numbers Zig's errors its own way, so new code that called it could take
one error for another. That is why the first reload loads everything. For
the same reason an object whose errors are not numbered as the last one's
(the table `@errorName` uses has changed, other than by growing: a restarted
watch build, say) is loaded whole again, and nothing earlier is sent on to it.

### Where the code goes

An arm64 branch reaches 128 MB and an `adrp` 4 GB, and a program has about
1.4 GB of free addresses after it before the system's shared libraries.

- A call that does not reach its target goes through a stub
  (`src/hot/fixup.zig`). There is a table of stubs before the code and one
  after it, so a load of more than 128 MB of code still reaches one.
- While there is room near the program, the code is put there and addresses
  the program's variables directly.
- After that the code goes wherever the kernel has room, and an address the
  code cannot reach is read from a slot beside it: `adrp` + `add` becomes
  `adrp` + `ldr` of the slot (`src/hot/relocate.zig`). That needs the
  address to be taken with an `add`, which Zig's own arm64 backend always
  does. LLVM also loads and stores straight off the `adrp`; a reload of such
  an object is refused once the near room is used up, and says so. A small
  app reloads thousands of times before that; restart then.

### An object a compiler keeps up to date

`zig build hot -fincremental --watch` with Zig's own backend rewrites the
object in place in well under a second, and such an object does not list
each relocation once: every write appends its relocations to those of all
the writes before and sorts the table again. The older entries are wrong
(their symbol numbers are an older table's, and some are for code that has
moved). `src/hot/fresh.zig` keeps the table of the object linked last; what
a newer table has at an address is what it had there before, then this
write's own entries, and only those are applied.

Without the table from before (the app was started on an object already
written several times), the last entry at each address is taken, each is
checked against the instruction it is for, and one that does not fit is left
out. The reload says so, and how many: restart the watch build then for an
object written once, or if the app misbehaves.

Applying a relocation is idempotent either way: what it adds to is read
from the object's bytes, never from memory already patched.

## Which compiler

The loader takes any arm64 Mach-O object of the program's own code, and the
program may be built and linked as usual. What decides how fast a save shows
is the compiler that writes the object:

- **A compiler whose own arm64 backend builds the app**, with
  `-fincremental --watch`: the object is rewritten in place, in well under a
  second. Stock Zig 0.17.0's arm64 backend does not build nanoui yet (on the
  counter example it grew past 13 GB and was stopped), so today this means a
  fork that carries a working one, such as
  [zorg](https://github.com/alchemist-editor/zorg), with `-Dllvm=false` and
  `-Dnew-linker=false` on the app's build.
- **Stock Zig 0.17.0, with LLVM** (its default on the Mac): every save
  compiles the whole object again, so a reload waits for a full LLVM build
  of the app's code (seconds for the examples, minutes for a large app).
  Such an object reloads only while there is room near the program (see
  above): enough for a small app's session of edits, then a restart.

## What needs a restart

- **A changed type that live values have.** A field added to the app's
  state struct, a different size for a global: the new code would read the
  old memory with the new layout. The reload says when a global's size
  grew; it cannot see a struct on the heap.
- **A new thread-local variable.** Threads already running have no storage
  for it. The reload is refused and says which.
- **Code that only runs once.** `main`, a window's options, a menu's
  template: they ran already.

## What stays old

A function pointer stored before the first reload still calls the program's
code, which is never changed: a callback kept in the app's state, a thread's
entry, an allocator's table. `nanoui.hot.remap(f)` gives the newest version
of `f` for the ones worth following. One taken from code a reload brought
follows later reloads by itself, as that copy is sent on.

Constants are per load: a pointer to one taken before a reload points at the
old copy, which stays valid.

## Cost

The first reload takes about as long as copying the code: 63 ms for the
counter example. Alchemist's editor is 154 MB of code in a 388 MB object:
0.2 to 0.3 s to link, and about a second from saving a file to the frame
drawn by the new code, with a compiler that rebuilds the object
incrementally.

Each reload keeps the loads before it mapped. The first is all of the app's
code and constants (about 190 MB for that editor, 3.4 MB for the gallery);
each after it is what changed: in the gallery, a changed label is three atoms
and about 10 KB, where reloading all of it took 3.4 MB the first time and,
as the compiler's object grows with every write, 20 MB by the seventh. The
new code has no unwind tables or debug information of its own: a stack
trace through it shows addresses.

## Tests

`zig build test-hot` (part of `zig build test` on an Apple silicon Mac)
builds `src/hot/fixture/`: a program that links later versions of one of
its own modules into itself and checks what each sees: the program's
variables, a thread-local, a variable an edit added, constants, functions by
name, a function an edit removed, and a version it has to refuse; and that
the second load is only what changed, leaves an unchanged function and
constant where the first put them, and sends the first one's copy of a
changed function on to the new one.
`src/hot/object.zig`, `atoms.zig`, `fixup.zig`, `fresh.zig` and `mem.zig` have unit tests
of their own, and `src/hot.zig` one for a watch that starts before the
object's folder exists.
