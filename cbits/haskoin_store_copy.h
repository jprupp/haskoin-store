/*
 * A copy of a file that shares its blocks with the source where the file
 * system can: the block and undo files of a node, taken into the folder of
 * the store at the start of a bootstrap.
 *
 * Why: the files of a node of a main network are 900 GB. On btrfs or XFS a
 * copy that shares the blocks (a reflink, the ioctl FICLONE) takes
 * milliseconds and no room, and the two files are independent from then
 * on: what the node writes later does not change the copy. Where the file
 * system cannot, or the two folders are on different drives, the bytes are
 * copied in the kernel (copy_file_range), and by read and write as the last
 * resort.
 *
 * The contract. haskoin_store_copy_file makes "target" (which must not
 * exist) a copy of "source" as it is at the time of the call, and syncs it
 * to the drive when "sync" is not 0. It returns 1 for a copy that shares
 * its blocks, 0 for a copy of the bytes, and -1 on a failure, with errno
 * set; a target that was started is then removed. A source that grows
 * during the call gives a copy of some length between the two: the reader
 * of a node's files stops at the last whole record.
 *
 * Haskoin.Store.Bootstrap.Take is the Haskell binding.
 */

#ifndef HASKOIN_STORE_COPY_H
#define HASKOIN_STORE_COPY_H

int haskoin_store_copy_file(const char *source, const char *target, int sync);

#endif
