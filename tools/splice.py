# Usage: splice.py W2C_DIR. Routes kwemu's entry points in the wasm2c kernel through the host.
# The kernel's own definitions of kw_run, kw_set_pgd, kw_flush_tlb_all and kw_flush_tlb_range
# (kwemu compiled into unkernel.wasm) are renamed to *_wasm, and the host defines the original
# names to call either the translated kwemu or native kwemu. wasm-opt dropped the constant cpu
# argument of kw_set_pgd and kw_flush_tlb_all, so their declarations below are shorter than
# kwemu's source signatures. Also writes kwcpu.zig with the kernel's wasm_kw_cpu address.
import re
import sys
from pathlib import Path
from typing import Final

ENTRY_POINTS: Final = ("kw_run", "kw_set_pgd", "kw_flush_tlb_all", "kw_flush_tlb_range")
WASM_DECLARATIONS: Final = (
    "\n"
    "u32 w2c_unkernel_kw_run_wasm(w2c_unkernel*, u64, u64);\n"
    "void w2c_unkernel_kw_set_pgd_wasm(w2c_unkernel*, u64);\n"
    "void w2c_unkernel_kw_flush_tlb_all_wasm(w2c_unkernel*);\n"
    "void w2c_unkernel_kw_flush_tlb_range_wasm(w2c_unkernel*, u64, u64, u64);\n"
)

# kw_set_pgd begins by storing its pgd argument 8 bytes into wasm_kw_cpu. wasm2c emits that store
# as the constant address in var_i0 followed by `var_j1 = var_p0`, near the top of the definition.
PGD_STORE: Final = re.compile(r"var_i0 = (\d+)u;\s*var_j1 = var_p0;")
PGD_OFFSET: Final = 8
PGD_STORE_WINDOW: Final = 2000


def definition(name: str) -> re.Pattern[str]:
    return re.compile(
        rf"^((?:u32|void) w2c_unkernel_{name})\((w2c_unkernel\* instance[^)]*)\) \{{", re.MULTILINE
    )


def guest_cpu(set_pgd_head: str) -> int:
    store = PGD_STORE.search(set_pgd_head)
    assert store, "no pgd store in kw_set_pgd"
    return int(store[1]) - PGD_OFFSET


def main() -> None:
    w2c = Path(sys.argv[1])
    done: set[str] = set()
    cpu_addr: int | None = None
    for source in sorted(w2c.glob("unkernel_*.c")):
        text = source.read_text()
        changed = False
        for name in ENTRY_POINTS:
            m = definition(name).search(text)
            if m is None:
                continue
            text = f"{text[: m.start()]}{m[1]}_wasm({m[2]}) {{{text[m.end() :]}"
            done.add(name)
            changed = True
            if name == "kw_set_pgd":
                cpu_addr = guest_cpu(text[m.start() : m.start() + PGD_STORE_WINDOW])
        if changed:
            source.write_text(text)
    assert done == set(ENTRY_POINTS), done
    assert cpu_addr is not None
    impl = w2c / "unkernel-impl.h"
    declarations = impl.read_text()
    if "kw_run_wasm" not in declarations:
        impl.write_text(declarations + WASM_DECLARATIONS)
    (w2c / "kwcpu.zig").write_text(f"pub const guest_cpu: u64 = {cpu_addr};\n")
    print("spliced", sorted(done), "wasm_kw_cpu =", cpu_addr)


if __name__ == "__main__":
    main()
