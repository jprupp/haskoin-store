# Packages in this folder

Each folder here is a package that the builds of `stack.yaml` and of
`flake.nix` link in place of its release, because the release has a
defect that matters to the store and no release has its fix yet. A folder
holds the source of the package, with its license, laid out by Ormolu
like the code of this repository, plus the fix and nothing else. When a
release has the fix, the folder goes.

A build without the `stack.yaml` or the `flake.nix` of this repository,
such as one of the package from Hackage with Cabal, links the releases
instead.

Change nothing else in the code of a folder, so that its diff against the
release, laid out the same way, stays the fix alone.

## recv-0.1.3

recv is the package that Warp reads each connection with. Its source is
in `recv/` of <https://github.com/yesodweb/wai>, under the BSD 3-clause
license (`recv-0.1.3/LICENSE`). 0.1.3 is the version of the snapshot of
`stack.yaml`. haskoin-indexer carries the same copy.

**What differs.** One function, `mallocBS` of
`Network/Socket/BufferPool/Buffer.hs`, which takes the blocks of 16 KiB
that Warp receives the requests in. recv takes each block with `malloc`,
and a finalizer frees it once the garbage collector finds it dead. Here
it takes the block with `mallocPlainForeignPtrBytes`, pinned in GHC's
heap, with no finalizer. To see the difference:

```console
$ stack unpack recv-0.1.3 --to /tmp/pristine
$ find /tmp/pristine/recv-0.1.3 -name '*.hs' -exec ormolu --mode inplace {} +
$ diff -ru /tmp/pristine/recv-0.1.3 vendor/recv-0.1.3
```

**Why.** The collector does not count the bytes of a block from `malloc`.
A block that is still in use at a minor collection or two reaches the old
generation, and then only a major collection frees it. A major collection
comes when the old generation has grown by its factor, and small requests
add little to it: under a steady load of them, dead blocks may pile up
outside the heap for as long as no major collection comes. In GHC's heap
the 16 KiB of each block count, so the major collections come as the
blocks do.

**Until then.** A build that links the recv of Hackage has no guard of
the store against this.

**When to delete it.** When a release of recv has the fix:

1. delete `vendor/recv-0.1.3`, its line in `extra-deps` of `stack.yaml`
   and its line in the overlay of `flake.nix`;
2. require that release in `package.yaml`, as `recv >= VERSION`, so that
   a build from Hackage gets it too.

If the snapshot moves to another version of recv before that, make the
change again on the source of that version, and check its diff as above.
