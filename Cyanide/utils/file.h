//
//  file.h
//  Cyanide
//
//  Created by seo on 3/29/26.
//

#ifndef file_h
#define file_h

#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <sys/types.h>

// xnu-10002.81.5/bsd/sys/vnode_internal.h
#define VISSHADOW       0x008000        /* vnode is a shadow file */
// xnu-10002.81.5/bsd/sys/mount.h
#define MNT_RDONLY      0x00000001      /* read only filesystem */

uint64_t hide_path(const char* path);
uint64_t reveal_path_by_vnode(uint64_t vnode);
int zero_system_file_page(const char* path, off_t offset);
// Write len bytes (<= one page) at a page-aligned offset through the same
// page-cache path as zero_system_file_page, verifying by readback. Used to
// put back a page that was zeroed earlier in the same boot (the zeroed
// page survives respring; only reboot or this write-back restores it).
int write_system_file_page(const char* path, off_t offset,
                           const void* bytes, size_t len);

#endif /* file_h */
