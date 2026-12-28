#!/usr/bin/env python3
"""Claude Code PreToolUse hook: deny Bash/Read calls that would print secrets.

Reads the hook JSON on stdin. Looks at the CONTENT of every file a printing
command names, plus commands that dump secrets by nature (kubectl get secret
-o yaml, ansible-vault view, helm get values ...). Output that is redacted
(sed ... REDACTED), counted, hashed or captured in a variable is allowed.
A guard against slips, not a sandbox: it cannot see inside scripts.
Never echoes a matched value. Tests: scripts/secret-print-guard.py --test
"""
import glob, json, os, re, shlex, sys, tempfile

TOKEN = re.compile(
    r"gh[pousr]_[A-Za-z0-9]{30,}|github_pat_\w{30,}|glpat-[\w-]{18,}|sk-ant-[\w-]{20,}"
    r"|AKIA[0-9A-Z]{16}|xox[abp]-[\w-]{20,}|tskey-[a-z]+-\w{8,}|-----BEGIN [A-Z ]*PRIVATE KEY"
    r"|\$2[aby]\$\d\d\$[./A-Za-z0-9]{53}"
    r"|\b(?:Token|Bearer)\s+(?=[A-Za-z0-9._-]*\d)[A-Za-z0-9._-]{24,}"
    r'|"auth":\s*"[A-Za-z0-9+/=]{16,}"|client-key-data:\s*\S{20,}')
K8S_SECRET = re.compile(r"^kind:\s*Secret\s*$", re.M)
KEYVAL = re.compile(
    r"^[^#\n]*?(?:password|passwd|token|secret|api_?key|credentials?|creds)[\w-]*[\"']?\s*[:=]\s*"
    r"[\"']?([^\s\"'#{}$<>]{8,})", re.I | re.M)
PLACEHOLDER = re.compile(r"change_?me|your[-_ ]|example|placeholder|xxx|redacted", re.I)
CONFIG_EXT = (".yml", ".yaml", ".json", ".env", ".toml", ".ini", ".conf", ".cfg")
SECRET_NAME = re.compile(r"(^|/)(\.env(\.(?!example)\w+)?|id_(rsa|ed25519|ecdsa)|vault_pass|\.netrc|\.pgpass)$")
PRINTERS = {"cat", "bat", "head", "tail", "less", "more", "sed", "awk", "gawk", "grep", "egrep", "rg", "ugrep",
            "jq", "yq", "diff", "cut", "sort", "uniq", "tac", "nl", "strings", "base64", "xxd", "tee", "git"}
SAFE_SINK = re.compile(r"^(wc|shasum|sha256sum|md5|md5sum|pbcopy|podman|docker)$")
SEARCH_WORD = re.compile(r"passw|token|secret|gh[ps]_|api_?key|cred", re.I)


# Checked by hand: dummy key headers only, no real secret (2026-12-24). Exact paths under ~/claude.
ALLOW = {os.path.expanduser("~/claude/AgentsConsole/repos/agents-deck/" + p) for p in (
    "clients/flutter/agents_ui/test/agents_client_test.dart",
    "backend/internal/redact/redact_test.go",
    "docs/protocol.md")}


def sensitive(path):
    """Reason string when the file holds a secret, else None."""
    if os.path.normpath(path) in ALLOW:
        return None
    if SECRET_NAME.search(path):
        return "is a credential file"
    try:
        if not os.path.isfile(path) or os.path.getsize(path) > 5_000_000:
            return None
        text = open(path, errors="ignore").read()
    except OSError:
        return None
    if text.startswith("$ANSIBLE_VAULT") or path.endswith(".example"):
        return None
    if TOKEN.search(text):
        return "contains a token or private key"
    if not path.endswith(CONFIG_EXT):
        return None
    if K8S_SECRET.search(text) and re.search(r"^(data|stringData):", text, re.M):
        return "is a Kubernetes Secret manifest"
    vals = [v for v in KEYVAL.findall(text) if not PLACEHOLDER.search(v)]
    # Random-looking value: mixed case + digit, or long hex.
    if any(re.fullmatch(r"[0-9a-f]{24,}", v) or
           (len(v) >= 16 and re.search(r"\d", v) and re.search(r"[a-z]", v) and re.search(r"[A-Z]", v)
            and not re.search(r"[/.:(]", v)) for v in vals):
        return "contains a password/token value"
    return None


def segments(cmd):
    """Split into pipelines: [[argv, ...], captured?]."""
    cmd = re.sub(r"<<-?\s*(['\"]?)(\w+)\1([^\n]*)\n.*?\n\s*\2(?=\n|$)", r"\3", cmd, flags=re.S)
    lex = shlex.shlex(cmd.replace("\\\n", " ").replace("\n", " ; "), posix=True, punctuation_chars="();|&")
    lex.whitespace_split, lex.commenters = True, ""
    pipes, cur, argv, captured, depth = [], [], [], False, []
    def end_pipe():
        nonlocal cur, argv
        if argv: cur.append(argv)
        if cur: pipes.append((cur, captured))
        cur, argv = [], []
    for t in lex:
        if t and set(t) <= set("();|&"):
            if t in ("|", "|&"):
                if argv: cur.append(argv)
                argv = []
                continue
            opens_capture = "(" in t and bool(argv) and re.match(r"^\w+=\$$", argv[-1])
            end_pipe()
            for c in t:
                if c == "(":
                    depth.append(captured); captured = captured or opens_capture
                elif c == ")" and depth:
                    captured = depth.pop()
        else:
            argv.append(t)
    end_pipe()
    return pipes


def strip_prefix(a):
    while a and (re.match(r"^\w+=", a[0]) or a[0] in
                 ("sudo", "env", "command", "time", "then", "do", "else", "if", "while", "!", "{", "nohup")):
        if a[0] == "env" and len(a) == 1:
            break
        a = a[1:]
    return a


def quiet_grep(a):
    return any(re.match(r"^-[a-zA-Z]*[lLcq]", x) or x in ("--count", "--quiet", "--files-with-matches")
               for x in a[1:])


def safe_after(rest):
    for a in rest:
        a = strip_prefix(a)
        if not a:
            continue
        n = os.path.basename(a[0])
        if any("REDACTED" in x for x in a) or SAFE_SINK.match(n) or (n in ("grep", "egrep", "rg") and quiet_grep(a)):
            return True
        if n == "kubectl" and "apply" in a:
            return True
        if n == "jq" and any(re.search(r"\bkeys\b", x) for x in a):
            return True
    return False


def dumps(a):
    """Commands that print secrets whatever file they touch."""
    n, s = os.path.basename(a[0]), " ".join(a[1:])
    out = re.search(r"(?:^|\s)(?:-o|--output)[ =]?(\S+)", s)
    fmt = out.group(1) if out else ""
    if n == "ansible-vault" and re.match(r"view\b|decrypt\b.*(--output[ =]-|/dev/stdout)", s):
        return "`ansible-vault view` prints the whole vault"
    if n == "kubectl":
        if re.search(r"\bget\b.*\bsecrets?\b", s) and re.match(r"yaml|json|go-template|custom-columns.*data", fmt):
            return "it prints Kubernetes Secret data"
        if re.search(r"\bget\b.*\b(deploy\w*|sts|statefulsets?|ds|daemonsets?|pods?|po|all)\b", s) and fmt in ("yaml", "json"):
            return "full workload YAML/JSON includes env values, which can hold tokens"
        if re.search(r"\bconfig view\b.*--raw", s):
            return "it prints kubeconfig keys"
        if re.search(r"\bexec\b.*\s(env|printenv)\s*$", s):
            return "it prints a container's environment"
    if n == "helm" and re.match(r"get (values|manifest|all)\b", s):
        return "Helm values/manifests can hold credentials"
    if n == "printenv" and len(a) == 1 or n == "env" and len(a) == 1:
        return "it prints the environment"
    if n in ("grep", "egrep", "rg", "ugrep") and not quiet_grep(a):
        pos = [x for x in a[1:] if not x.startswith("-")]
        rec = n == "rg" or any(re.match(r"^-[a-zA-Z]*[rR]", x) for x in a[1:])
        if rec and pos and SEARCH_WORD.search(pos[0]):
            return "a recursive search for secret words prints the values it finds"
    return None


def check_bash(cmd, cwd, level=0):
    for pipe, captured in segments(cmd):
        if captured:
            continue
        for i, raw in enumerate(pipe):
            a = strip_prefix(raw)
            if not a:
                continue
            n = os.path.basename(a[0])
            if n == "cd" and len(a) > 1:
                cwd = os.path.join(cwd, os.path.expanduser(a[1]))
                continue
            if safe_after(pipe[i + 1:]) or any("REDACTED" in x for x in a):
                continue
            if any(re.match(r"^1?>>?(?!&)", x) for x in a):  # stdout goes to a file
                continue
            if n in ("ssh", "bash", "sh", "zsh", "eval") and level < 2:
                for x in a[1:]:
                    if " " in x and (r := check_bash(x, cwd, level + 1)):
                        return r
                continue
            if r := dumps(a):
                return r
            if n not in PRINTERS or (n in ("grep", "egrep", "rg", "ugrep") and quiet_grep(a)):
                continue
            if n == "jq" and any(re.search(r"\bkeys\b", x) for x in a):
                continue
            if n == "sed" and any(re.match(r"^-[a-zA-Z]*i", x) for x in a[1:]):
                continue
            if n == "git" and (len(a) < 2 or a[1] not in ("show", "cat-file", "diff")):
                continue
            for x in a[1:]:
                x = x.lstrip("<")
                if n == "git" and ":" in x:
                    x = x.split(":", 1)[1]
                if not x or x.startswith("-"):
                    continue
                p = os.path.join(cwd, os.path.expandvars(os.path.expanduser(x)))
                for f in (glob.glob(p)[:200] if re.search(r"[*?\[]", x) else [p]):
                    if r := sensitive(f):
                        return f"{os.path.relpath(f, cwd)} {r}"
    return None


def decide(data):
    ti, cwd = data.get("tool_input", {}), data.get("cwd") or os.getcwd()
    if data.get("tool_name") == "Read":
        p = ti.get("file_path", "")
        r = sensitive(p)
        return f"{p} {r}" if r else None
    return check_bash(ti.get("command", ""), cwd)


def test():
    fake = "ghp_" + "a1B2" * 9
    with tempfile.TemporaryDirectory() as d:
        w = lambda n, s: open(os.path.join(d, n), "w").write(s)
        w("values.yml", f"extraEnv:\n  - name: X\n    value: u:{fake}\n")
        w("secret.yml", "kind: Secret\nstringData:\n  a: b\n")
        w("pw.yml", "db_password: aB3dE5gH7jK9mN1pQ\n")
        w("bearer.yml", "apiKeyValue: Token " + "a1b2" * 10 + "\n")
        w("bcrypt.yml", "adminPw: $2a$10$" + "aB3" * 17 + "cd\n")
        w("ok.yml", 'x_token: "{{ vault_token }}"\nsecretName: argocd-server-tls\n')
        w("vault.yml", "$ANSIBLE_VAULT;1.1;AES256\n6162\n")
        deny = ["cat values.yml", "head -5 values.yml | cut -c1-80", "cd . && sed -n 1,20p secret.yml", "cat *.yml", "cat bearer.yml", "cat bcrypt.yml",
                "grep -n value values.yml", "cat < pw.yml", "ssh host 'cat ~/x; cat values.yml'", "echo hi; cat pw.yml",
                "kubectl get secret x -n y -o yaml", "kubectl -n a get deploy b -o json", "ansible-vault view vault.yml",
                "ansible-vault view vault.yml | grep ghcr_token", "helm get values foo -n bar", "grep -rn token .",
                "git show HEAD:values.yml", "kubectl exec -n a p -- env", "echo $(cat values.yml)", "cat values.yml 2>/dev/null"]
        allow = ["cat ok.yml", "cat vault.yml", "grep -c value values.yml", "grep -rl ghp_ .", "ls -la", "git status",
                 "cat values.yml | sed -E 's/ghp_[A-Za-z0-9]+/<REDACTED>/g'", "X=$(cat values.yml)", "shasum values.yml",
                 "kubectl get secrets -A", "kubectl get pods -A", "ansible-vault view vault.yml | grep -c '^x:'",
                 "git commit -m 'never cat values.yml'", "cat > new.txt <<'EOF'\ncat values.yml\nEOF",
                 "ansible-vault edit vault.yml", "kubectl apply -f secret.yml", "git diff --stat",
                 "ansible-playbook x.yml 2>&1 | tail -3"]
        bad = [("should deny", c) for c in deny if not check_bash(c, d)] + \
              [("should allow", c) for c in allow if check_bash(c, d)]
        for f, want in (("values.yml", 1), ("ok.yml", 0), ("vault.yml", 0)):
            if bool(decide({"tool_name": "Read", "tool_input": {"file_path": os.path.join(d, f)}})) != bool(want):
                bad.append(("Read wrong", f))
    for b in bad: print(*b, sep=": ")
    print(f"{len(deny) + len(allow) + 3 - len(bad)}/{len(deny) + len(allow) + 3} passed")
    return bool(bad)


if __name__ == "__main__":
    if "--test" in sys.argv:
        sys.exit(test())
    try:
        reason = decide(json.load(sys.stdin))
    except Exception as e:  # unparsable shell: do not brick the session, but say so
        print(f"secret-print-guard could not check this call ({type(e).__name__})", file=sys.stderr)
        sys.exit(1)
    if reason:
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
              "permissionDecisionReason": f"Secret guard: {reason}. List key names or use grep -l/-c, or pipe through "
              "sed -E 's/<pattern>/<REDACTED>/g' that really covers the value. Do not work around this guard."}}))
