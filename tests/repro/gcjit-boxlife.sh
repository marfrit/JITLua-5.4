#!/bin/sh
# Sanity probe for experiment E3 (step 6 of docs/gcjit-fault.md; kept for traceability). It patches src/: run it in a throwaway checkout.
# Question: is the E3 patch (never free an interned int64 box) actually active on
# this build? A box-holding table is dropped and collected; if the boxes are
# freed, the heap returns to its old size; if they are kept, it does not.
SAVE=/tmp/gcjit-save2
mkdir -p $SAVE; cp src/lj_gc.c $SAVE/
cat > /tmp/boxlife.lua <<'EOF'
collectgarbage("collect")
local before = collectgarbage("count")
local t = {}
for i = 1, 200000 do t[i] = (i << 42) + 1 end   -- outside int47: every value is boxed
local mid = collectgarbage("count")
t = nil
collectgarbage("collect"); collectgarbage("collect")
local after = collectgarbage("count")
print(("before=%.0f mid=%.0f after=%.0f kept=%.0f"):format(before, mid, after, after - before))
EOF
make -j4 >/dev/null 2>&1 || { echo "build FAIL"; exit 1; }
echo "BASE  $(uname -m): $(./src/luajit /tmp/boxlife.lua)"
python3 - <<'EOF'
import sys
p='src/lj_gc.c'; s=open(p).read()
old="""    if (((o->gch.marked ^ LJ_GC_WHITES) & ow)) {  /* Black or current white? */
      lj_assertG(!isdead(g, o) || (o->gch.marked & LJ_GC_FIXED),
		 "sweep of undead object");"""
new="""    /* EXPERIMENT E3 (discrimination, not a fix): an interned int64 box is
    ** never freed -- it stays on the alive side of every sweep.
    */
    if (((o->gch.marked ^ LJ_GC_WHITES) & ow) ||
	(o->gch.gct == ~LJ_TUDATA && gco2ud(o)->udtype == UDTYPE_I64BOX)) {
      lj_assertG(!isdead(g, o) || (o->gch.marked & LJ_GC_FIXED),
		 "sweep of undead object");"""
if s.count(old) != 1: sys.exit("E3 anchor count %d" % s.count(old))
open(p,'w').write(s.replace(old,new)); print("E3 applied")
EOF
make -j4 >/dev/null 2>&1 || { echo "build E3 FAIL"; exit 1; }
echo "E3    $(uname -m): $(./src/luajit /tmp/boxlife.lua)"
cp $SAVE/lj_gc.c src/
