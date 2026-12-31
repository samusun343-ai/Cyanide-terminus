//
//  hide_home_bar.h
//  Cyanide
//
//  Hide: zero page 0 of MaterialKit's Assets.car in the page cache
//  (DirtyZero-style). The zeroed page survives a respring; only a reboot
//  or writing the original page back restores the stock home bar.
//  Apply therefore saves the original page first (this boot only) so
//  restore can write it back. If the page was already zeroed without a
//  backup from this boot (repo tweak, older build), restore cannot
//  invent the original bytes and returns false: reboot to restore.
//

#ifndef hide_home_bar_h
#define hide_home_bar_h

#include <stdbool.h>

bool hide_home_bar_apply(void);
bool hide_home_bar_restore(void);
// YES when a same-boot backup of the original page exists, so restore
// can write it back without a reboot.
bool hide_home_bar_has_restorable_backup(void);

#endif /* hide_home_bar_h */
