#!/usr/bin/env python3
"""MT Patch A: exact-5 NSInvocation helper + fail-closed >4-arg guards.

Plan: analysis/overnight-mt-plan.md section 2. The cached-invocation path
used to cap numUserArgs at 4 and still dispatch a 5-arg selector with the
trailing argument unset; the async/struct-ret helpers had the same latent
truncation; and the slow path leaked the retained NSMethodSignature on
every call. r_msg2_main_raw5 is the cache-bypassing exact-5 slow path.
Static only, no device.
"""
import pathlib
ROOT = pathlib.Path(__file__).resolve().parents[2]
H = (ROOT / "Cyanide/tweaks/remote_objc.h").read_text()
M = (ROOT / "Cyanide/tweaks/remote_objc.m").read_text()


def fn(src, start, end):
    i = src.index(start)
    return src[i:src.index(end, i)]


# 1. Header: exact-5 declaration after the 4-arg raw declaration, with the
#    fail-closed / cache-bypass contract documented.
decl = fn(H, "uint64_t r_msg2_main_raw5(", "bool     r_msg2_main_struct_ret")
for i in range(5):
    assert f"const void *a{i}, size_t a{i}Size" in decl, i
assert H.index("r_msg2_main_raw(") < H.index("r_msg2_main_raw5(")
for token in ("Fails closed", "bypassed", "exactly 5 user arguments",
              "r_last_main_sent() false"):
    assert token in H, token

# 2. No cap-and-dispatch anywhere: every >4-arg path rejects instead.
assert "numUserArgs > 4" not in M
assert "maxUserArgs > 4" not in M

# 3. Cached builder: >6 total args releases the retained signature and
#    returns the zeroed victim (caller falls back, nothing cached), and
#    the guard runs before any invocation is built.
entry = fn(M, "static RemoteInvocationEntry *r_inv_entry(",
           "typedef enum {")
guard = entry.index("if (setupOK && numArgs > 6)")
assert guard < entry.index("invocationWithMethodSignature:")
assert 'r_msg(sig, r_sel("release")' in entry[guard:]
assert "return victim;" in entry[guard:]
assert "cacheable, slow path decides" in entry

# 4. Generalised slow path: exact mode requires n+2, legacy keeps the
#    at-most-4 contract; the count check precedes any setter/dispatch.
raw_n = fn(M, "static uint64_t r_msg_main_raw_n(",
           "\nuint64_t r_msg_main_raw(")
assert "exact ? (numArgs != n + 2) : (numArgs < 2 || numArgs > 6)" in raw_n
assert "uint64_t maxUserArgs = exact ? n : (numArgs - 2);" in raw_n
assert raw_n.index("numArgs != n + 2") < raw_n.index('"setTarget:"')
# Exact mode validates every buffer before touching the remote process.
assert "if (!argData[i] || !argSizes[i]) return 0;" in raw_n
assert raw_n.index("!argData[i]") < raw_n.index("r_method_signature")
# Status flags reset up front; sent only immediately before dispatch,
# after setters and retainArguments have verifiably landed.
assert raw_n.index("t_r_main_sent = false;") < \
    raw_n.index("t_r_main_sent = true;")
assert raw_n.index("if (!argsOK) goto out;") < \
    raw_n.index("t_r_main_sent = true;")
assert raw_n.index('"retainArguments"') < \
    raw_n.index("t_r_main_sent = true;")
assert raw_n.index("t_r_main_sent = true;") < \
    raw_n.index("r_invoke_on_main_wait(inv, performSel, invokeSel);")
# Signature leak fix: single goto-out releases invocation then the
# retained signature exactly once, on every path; ok flag set after the
# releases so they cannot clobber it.
out = raw_n[raw_n.index("\nout:"):]
assert 'if (inv) r_msg2(inv, "release"' in out
assert 'if (r_is_objc_ptr(sig)) r_msg(sig, r_sel("release")' in out
assert out.index('"release"') < out.index("t_r_main_ok = retOK;")
assert "return retOK ? ret : 0;" in out
assert raw_n.count("goto out;") >= 6
assert "r_method_signature(obj, sel);   // retained" in raw_n
# The slow path itself never uses the cache or the vphone bridge.
assert "r_msg_main_cached" not in raw_n
assert "objc_msgSend_main" not in raw_n

# 5. Legacy wrapper unchanged in shape: cached first, NOT_DISPATCHED
#    falls through to the non-exact slow path with a NULL 5th buffer.
legacy = fn(M, "\nuint64_t r_msg_main_raw(", "\nuint64_t r_msg2_main_raw5(")
assert "r_msg_main_cached(obj, sel, cachedArgs, cachedSizes, &cachedRet)" \
    in legacy
assert "cached != R_CACHED_NOT_DISPATCHED" in legacy
assert "t_r_main_ok = (cached == R_CACHED_OK);" in legacy
assert "r_msg_main_raw_n(obj, sel, argData, argSizes, 4, false)" in legacy
assert "{ a0, a1, a2, a3, NULL }" in legacy

# 6. raw5: both flags reset before any validation return (no stale
#    sent), all five buffers validated, then straight to the exact slow
#    path -- no cache, no bridge, no 4-arg helper.
raw5 = fn(M, "\nuint64_t r_msg2_main_raw5(", "\nuint64_t r_msg_main(")
assert raw5.index("t_r_main_sent = false;") < raw5.index("return 0;")
assert raw5.index("t_r_main_ok = false;") < raw5.index("return 0;")
assert "for (int i = 0; i < 5; i++)" in raw5
assert "if (!argData[i] || !argSizes[i]) return 0;" in raw5
assert "{ a0, a1, a2, a3, a4 }" in raw5
assert "r_msg_main_raw_n(obj, sel, argData, argSizes, 5, true)" in raw5
assert "r_msg_main_cached" not in raw5
assert "objc_msgSend_main" not in raw5
assert "r_msg_main_raw(" not in raw5
assert "r_settle_for(selName);" in raw5

# 7. Optional guards from the plan: async and struct-ret also fail
#    closed on >4 user args instead of dispatching truncated.
async_fn = fn(M, "static bool r_msg2_main_async_args(",
              "\nbool r_msg2_main_async(")
assert "if (!t_r_last_ok || numArgs < 2 || numArgs > 6)" in async_fn
assert async_fn.index("numArgs > 6") < async_fn.index('"setTarget:"')
# Async signature is not retained: the guard releases only the
# invocation, never sig (that would over-release).
guard_block = async_fn[async_fn.index("numArgs > 6"):]
guard_block = guard_block[:guard_block.index("bool argsOK")]
assert 'r_msg2(inv, "release"' in guard_block
assert "sig" not in guard_block.split("return false;")[0].split("{", 1)[1]

struct_fn = fn(M, "bool r_msg2_main_struct_ret(",
               "\n// [obj selName:a0]")
assert "if (!t_r_last_ok || numArgs < 2 || numArgs > 6) goto out;" \
    in struct_fn
assert struct_fn.index("numArgs > 6") < struct_fn.index('"setTarget:"')
# Its goto out releases invocation and retained signature.
sout = struct_fn[struct_fn.index("\nout:"):]
assert 'if (inv) r_msg2(inv, "release"' in sout
assert 'r_msg(sig, r_sel("release")' in sout

# 8. Crude balance sanity for both edited files.
for src in (H, M):
    assert src.count("{") == src.count("}")
    assert src.count("(") == src.count(")")

print("mt raw5 ok")
