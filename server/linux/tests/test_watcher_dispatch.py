#!/usr/bin/env python3
"""test_watcher_dispatch.py - STEP 69B.2.4 item 1 offline regression.

PLATFORM-INDEPENDENT guard for the watcher functional test's DISPATCH CONTRACT.
The STEP 69B.2.3 watcher suite registers four test sections and main() calls
every registered section as test_fn(timeout); a zero-argument section (the
t0 defect found by the independent owner review) is a definite runtime
blocker that the non-Linux early-exit guard hid from every development
machine. This suite proves the contract WITHOUT Linux, root, systemd or any
installation:

  D1  the WATCHER_TESTS dispatch registry exists and contains exactly the four
      expected section functions, each reachable as a module-level function;
  D2  every registered section signature GENUINELY BINDS to the dispatcher's
      call shape (inspect.signature().bind - one positional argument), so no
      section can raise TypeError at dispatch time;
  D3  main() actually dispatches FROM the registry: the AST of the watcher
      module shows its dispatch loop iterating WATCHER_TESTS and calling each
      section with exactly one positional argument (the shape D2 binds);
  D4  an AST undefined-name audit of the whole watcher module catches
      NameError-class defects (typo'd identifiers) hiding behind the non-Linux
      early-exit guard - every loaded name resolves to a binding in the module
      or to a builtin;
  D5  every attribute the watcher module reads off the cross-module aliases
      (e2e / contract / store / tv) EXISTS on the real imported module, so no
      AttributeError hides behind the platform guard;
  D6  the module entry point's documented exit-code contract holds on this
      platform (non-Linux development machine -> exit 2 "NOT RUN").

Exit codes: 0 = all checks passed; 1 = any check failed (fail closed).
"""

import ast
import builtins
import inspect
import os
import sys

_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

import test_watcher_functional as wf  # noqa: E402

EXPECTED_SECTIONS = (
    "t0_sentinel_survival_and_refusal_gate",
    "t1_genuine_candidate_earns_pass_automatically",
    "t2_request_only_never_passes_automatically",
    "t3_final_host_state",
)

PASS_COUNT = 0
FAILURES = []


def check(name, condition, detail=""):
    global PASS_COUNT
    if condition:
        PASS_COUNT += 1
    else:
        FAILURES.append(name)
        print("  FAIL: %s -- %s" % (name, str(detail)[:300]))


def section(title):
    print("")
    print("== %s ==" % title)


# ---------------------------------------------------------------------------
# D1 - the dispatch registry
# ---------------------------------------------------------------------------

def check_registry():
    section("D1. the WATCHER_TESTS dispatch registry")
    registry = getattr(wf, "WATCHER_TESTS", None)
    check("D1a.registry-exists-and-is-tuple",
          isinstance(registry, tuple),
          "the watcher module must expose WATCHER_TESTS as a tuple")
    if not isinstance(registry, tuple):
        return
    names = tuple(getattr(fn, "__name__", None) for fn in registry)
    check("D1b.registry-contains-exactly-the-four-sections",
          names == EXPECTED_SECTIONS,
          "registry=%r expected=%r" % (names, EXPECTED_SECTIONS))
    # A section must be reachable as a module-level attribute of the watcher
    # module (that is what main() dispatches and what the AST audit covers).
    unreachable = [n for n in EXPECTED_SECTIONS
                   if not callable(getattr(wf, n, None))]
    check("D1c.every-registered-section-is-module-level-callable",
          not unreachable,
          "not callable as module attributes: %r" % unreachable)


# ---------------------------------------------------------------------------
# D2 - genuine signature binding against the dispatcher's call shape
# ---------------------------------------------------------------------------

def check_signature_binding():
    section("D2. every registered section binds to the dispatcher's call shape")
    registry = getattr(wf, "WATCHER_TESTS", ())
    for fn in registry:
        name = getattr(fn, "__name__", "<unnamed>")
        try:
            sig = inspect.signature(fn)
        except (TypeError, ValueError) as exc:
            check("D2.bind.%s" % name, False,
                  "inspect.signature failed: %s" % exc)
            continue
        try:
            # The dispatcher's EXACT call shape: test_fn(timeout) - one
            # positional argument. This is the genuine invocation mechanism
            # required by STEP 69B.2.4 item 1 (not py_compile).
            sig.bind(120)
        except TypeError as exc:
            check("D2.bind.%s" % name, False,
                  "signature %s cannot receive the dispatcher's "
                  "test_fn(timeout) call: %s" % (sig, exc))
        else:
            check("D2.bind.%s" % name, True)


# ---------------------------------------------------------------------------
# D3 - main() dispatches FROM the registry with one positional argument
# ---------------------------------------------------------------------------

def check_main_dispatch_wiring():
    section("D3. main() dispatch wiring (AST of the watcher module)")
    try:
        with open(wf.__file__, "r", encoding="utf-8") as handle:
            tree = ast.parse(handle.read(), filename=wf.__file__)
    except OSError as exc:
        check("D3.a.source-readable", False, str(exc))
        return
    check("D3.a.source-readable", True)

    main_fn = None
    for node in ast.walk(tree):
        if (isinstance(node, ast.FunctionDef) and node.name == "main"):
            main_fn = node
            break
    if main_fn is None:
        check("D3.b.main-exists", False, "no main() found")
        return
    check("D3.b.main-exists", True)

    # The dispatch loop must iterate the registry and call each section with
    # exactly one positional argument.
    loop = None
    for node in ast.walk(main_fn):
        if (isinstance(node, ast.For)
                and isinstance(node.iter, ast.Name)
                and node.iter.id == "WATCHER_TESTS"):
            loop = node
            break
    check("D3.c.dispatch-loop-iterates-WATCHER_TESTS", loop is not None,
          "main() does not iterate the WATCHER_TESTS registry")
    if loop is None:
        return

    target = loop.target
    if not isinstance(target, ast.Name):
        check("D3.d.dispatch-target-is-a-name", False,
              "the loop target is not a plain name: %r" % ast.dump(target))
        return
    check("D3.d.dispatch-target-is-a-name", True)

    calls = [node for node in ast.walk(loop)
             if isinstance(node, ast.Call)
             and isinstance(node.func, ast.Name)
             and node.func.id == target.id]
    check("D3.e.dispatch-calls-the-loop-target", len(calls) == 1,
          "expected exactly one %s(...) call in the dispatch loop, found %d"
          % (target.id, len(calls)))
    if len(calls) != 1:
        return
    call = calls[0]
    positional_ok = (len(call.args) == 1 and not call.keywords
                     and isinstance(call.args[0], ast.Name))
    check("D3.f.dispatch-passes-exactly-one-positional-argument",
          positional_ok,
          "the dispatch call has args=%d keywords=%d; the registry contract "
          "requires exactly one positional argument (timeout)"
          % (len(call.args), len(call.keywords)))


# ---------------------------------------------------------------------------
# D4 - undefined-name audit (NameError-class defects behind the platform guard)
# ---------------------------------------------------------------------------

def _bound_names(tree):
    """Every name bound SOMEWHERE in the module (conservative: includes
    function-local bindings). A name that appears in Load context but is
    bound nowhere in the file and is not a builtin is a genuine defect."""
    bound = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Name) and isinstance(node.ctx, ast.Store):
            bound.add(node.id)
        elif isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            bound.add(node.name)
            args = node.args
            arg_list = (list(getattr(args, "posonlyargs", []))
                        + list(args.args) + list(args.kwonlyargs))
            for arg in arg_list:
                bound.add(arg.arg)
            if args.vararg is not None:
                bound.add(args.vararg.arg)
            if args.kwarg is not None:
                bound.add(args.kwarg.arg)
        elif isinstance(node, ast.ClassDef):
            bound.add(node.name)
        elif isinstance(node, ast.Import):
            for alias in node.names:
                bound.add(alias.asname or alias.name.split(".")[0])
        elif isinstance(node, ast.ImportFrom):
            for alias in node.names:
                bound.add(alias.asname or alias.name)
        elif isinstance(node, ast.ExceptHandler) and node.name:
            bound.add(node.name)
        elif isinstance(node, ast.Global):
            bound.update(node.names)
    return bound


def check_undefined_names():
    section("D4. undefined-name audit of the watcher module")
    try:
        with open(wf.__file__, "r", encoding="utf-8") as handle:
            tree = ast.parse(handle.read(), filename=wf.__file__)
    except OSError as exc:
        check("D4.source-readable", False, str(exc))
        return
    bound = _bound_names(tree)
    builtin_names = set(dir(builtins))
    # Interpreter-provided module globals (set by the import machinery, not by
    # any binding statement in the file).
    implicit = {"__file__", "__name__", "__doc__", "__spec__",
                "__package__", "__builtins__", "__debug__", "__loader__",
                "__annotations__"}
    free = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Name) and isinstance(node.ctx, ast.Load):
            if (node.id not in bound and node.id not in builtin_names
                    and node.id not in implicit):
                free.add(node.id)
    check("D4.no-undefined-names", not free,
          "undefined name(s) in test_watcher_functional.py: %r"
          % sorted(free))


# ---------------------------------------------------------------------------
# D5 - cross-module attribute existence (AttributeError-class defects)
# ---------------------------------------------------------------------------

def check_cross_module_attributes():
    section("D5. cross-module attribute audit (e2e/contract/store/tv)")
    import test_end_to_end_69b21 as e2e
    import ab_server_contract as contract
    import ab_result_store as store
    import ab_trusted_validation as tv
    modules = {"e2e": e2e, "contract": contract,
               "store": store, "tv": tv}
    try:
        with open(wf.__file__, "r", encoding="utf-8") as handle:
            tree = ast.parse(handle.read(), filename=wf.__file__)
    except OSError as exc:
        check("D5.source-readable", False, str(exc))
        return
    missing = []
    for node in ast.walk(tree):
        if (isinstance(node, ast.Attribute)
                and isinstance(node.value, ast.Name)
                and node.value.id in modules):
            mod = modules[node.value.id]
            if not hasattr(mod, node.attr):
                missing.append("%s.%s" % (node.value.id, node.attr))
    check("D5.all-cross-module-attributes-exist", not missing,
          "the watcher module reads missing attributes: %r"
          % sorted(set(missing)))


# ---------------------------------------------------------------------------
# D6 - the entry point's exit-code contract on this platform
# ---------------------------------------------------------------------------

def check_entry_point_contract():
    section("D6. main() exit-code contract on a development machine")
    if sys.platform == "linux":
        # On Linux the entry point would run the LIVE suite (or fail closed on
        # prerequisites); its exit-code contract is exercised by the installer.
        print("  SKIP: D6.entry-point-exit-contract (this host IS Linux; the "
              "live contract is exercised on the isolated test host)")
        return
    rc = wf.main()
    check("D6.entry-point-exit-contract-non-linux", rc == 2,
          "main() returned %r on a non-Linux platform; the documented "
          "contract is exit 2 (NOT RUN)" % rc)


def main():
    print("watcher dispatch regression: platform=%s python=%s"
          % (sys.platform, sys.version.split()[0]))
    check_registry()
    check_signature_binding()
    check_main_dispatch_wiring()
    check_undefined_names()
    check_cross_module_attributes()
    check_entry_point_contract()
    print("")
    print("WATCHER DISPATCH: %d checks passed, %d failed"
          % (PASS_COUNT, len(FAILURES)))
    if FAILURES:
        for name in FAILURES:
            print("  FAILED: %s" % name)
        print("FAIL CLOSED: no success established.")
        return 1
    print("all watcher dispatch checks passed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())