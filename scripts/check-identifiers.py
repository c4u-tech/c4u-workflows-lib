#!/usr/bin/env python3
"""Confere as palavras dos nomes de contrato contra um vocabulário versionado.

Um nome de contrato é o que uma máquina lê e que custa caro mudar: id de job, de
passo, de entrada e de saída dos workflows (.yml e .yaml), variável da CI (vars.X,
secrets.X, vars['X']), nome de arquivo (todo .sh, .py e .mjs rastreado, e tudo em
scripts/, o arquivo de dados também: outro script o lê pelo nome) e marcador de
saída. Cada nome vira palavras, e toda palavra tem de estar em
scripts/identifier-words.txt: identificadores em inglês, prosa em português, e nome
próprio não se traduz. Uma palavra do vocabulário que nenhum nome usa também é
achado, para a lista não guardar sobra.
A seção opcional `# pending` guarda a palavra de um achado com custo enquanto o
operador decide: o nome que a usa passa, com um aviso `AVISO pendente: <palavra>`.
Quando há palavra fora do vocabulário, a última linha antes do resumo diz como
resolver.

O portão falha alto quando não consegue ler: classe com arquivos e nenhum nome,
workflow sem name: ou sem job, estilo de fluxo ({…}, […]) numa seção do workflow
que ele lê e num item da lista de passos, um mapa em fluxo no on: e nos gatilhos
workflow_call e workflow_dispatch, e um arquivo rastreado em .github/workflows/ que
o script não sabe ler (um que não é YAML, ou numa subpasta). Arquivo ilegível é erro
de saída 2.

Uso: check-identifiers.py [--root <dir>] [--words <arquivo>] [--markers <arquivo>] [--list]
Os caminhos relativos de --words e --markers são do diretório corrente; sem eles, os
arquivos são os de scripts/ sob a raiz.
Saída 0: tudo certo; 1: há achado; 2: uso errado, arquivo ilegível ou arquivo de
palavras malformado. Com --list, os nomes vão para a saída e os achados de leitura
para o erro padrão, com saída 1.
Só a biblioteca padrão: os YAML são lidos por indentação, linha a linha.
"""

import argparse
import os
import re
import subprocess
import sys

CLASSES = [
    "workflow",
    "ci-variable",
    "script",
    "marker",
]

# Classes que podem, legitimamente, não ter nome nenhum.
MAY_BE_EMPTY = {"marker", "ci-variable"}

# As árvores de exemplo da tabela de casos não são nomes do repositório.
FIXTURES = "tests/identifiers/"

WORDS_DEFAULT = "scripts/identifier-words.txt"
MARKERS_DEFAULT = "scripts/output-markers.txt"
SECTIONS = ("english", "proper-names")
# A seção opcional das palavras de um achado com custo, que espera a decisão do operador:
# passa com aviso, e não reprova.
PENDING = "pending"

# As seções de workflow de onde o script tira nomes: estilo de fluxo nelas é achado.
WATCHED = {"inputs", "outputs", "secrets", "jobs", "steps"}

# O on: e os gatilhos que têm entradas: um mapa em fluxo neles esconderia as entradas.
# Uma lista (`on: [push, pull_request]`), um escalar e o mapa vazio são legítimos.
TRIGGERS = {"on", "workflow_call", "workflow_dispatch"}


# A linha que fecha a saída quando há palavra fora do vocabulário: como resolver.
HOW_TO_RESOLVE = (
    "Como resolver: renomeie o nome; se a palavra é inglês, acrescente-a a "
    "scripts/identifier-words.txt, em # english, no mesmo PR; nome de produto, marca "
    "ou ferramenta vai em # proper-names; palavra em português não entra na lista."
)

UNREAD = "arquivo que o script não lê"


class UsageError(Exception):
    """Erro de uso ou de arquivo de entrada: saída 2."""


# --- nomes em palavras -------------------------------------------------------

SEPARATORS = re.compile(r"[-_./: ]+")


def camel_split(piece):
    """Corta em fronteira de camelCase.

    Corta antes de uma maiúscula que vem depois de minúscula ou dígito
    (buildId, S3Bucket) e antes da última maiúscula de uma sequência de duas ou
    mais seguida de minúscula (HTTPServer, IOError). Uma maiúscula sozinha antes da
    seguinte não se separa, e por isso IPv4 e OAuth ficam inteiros; um `s` sozinho
    depois de uma sigla é o plural dela (URLs, APIs).
    """
    cuts = [0]
    for i in range(1, len(piece)):
        cur, prev = piece[i], piece[i - 1]
        if not cur.isupper():
            continue
        if prev.islower() or prev.isdigit():
            cuts.append(i)
        elif prev.isupper() and i + 1 < len(piece) and piece[i + 1].islower():
            plural = piece[i + 1] == "s" and (i + 2 == len(piece) or not piece[i + 2].islower())
            if plural:
                continue
            run = 0
            j = i - 1
            while j >= 0 and piece[j].isupper():
                run += 1
                j -= 1
            if run >= 2:
                cuts.append(i)
    cuts.append(len(piece))
    return [piece[a:b] for a, b in zip(cuts, cuts[1:]) if piece[a:b]]


def words_of(name):
    """As palavras de um nome, em minúsculas; pedaços só de dígitos ficam de fora."""
    out = []
    for piece in SEPARATORS.split(name):
        for word in camel_split(piece):
            word = word.lower()
            if word and not word.isdigit():
                out.append(word)
    return out


# --- YAML por indentação -----------------------------------------------------

KEY_LINE = re.compile(
    r"""^(?P<indent>\ *)(?P<dash>-\ +)?
        (?P<key>"[^"]*"|'[^']*'|[^\s#'"\-\[{][^:#]*?|-[^\s:#][^:#]*?)
        :(?:\ +(?P<value>.*))?$""",
    re.VERBOSE,
)
BLOCK_SCALAR = re.compile(r"^[|>][-+0-9]*\s*(#.*)?$")


def unquote(text):
    text = text.strip()
    if len(text) >= 2 and text[0] == text[-1] and text[0] in "\"'":
        return text[1:-1]
    return text


def scalar(value):
    """O valor de uma linha `chave: valor`, sem comentário e sem aspas."""
    value = (value or "").strip()
    if value and value[0] in "\"'":
        quote = value[0]
        end = value.find(quote, 1)
        return value[1:end] if end > 0 else value[1:]
    return re.sub(r"\s+#.*$", "", value).strip()


def classify_lines(text):
    """Cada linha crua, com o tipo: blank, comment, body (de bloco literal) ou content."""
    out = []
    skip_deeper_than = None
    for raw in text.splitlines():
        line = raw.rstrip()
        stripped = line.lstrip(" ")
        indent = len(line) - len(stripped)
        if skip_deeper_than is not None:
            if not stripped or indent > skip_deeper_than:
                out.append(("body", line))
                continue
            skip_deeper_than = None
        if not stripped:
            out.append(("blank", line))
            continue
        if stripped.startswith("#"):
            out.append(("comment", line))
            continue
        out.append(("content", line))
        m = KEY_LINE.match(line)
        if m and m.group("value") is not None and BLOCK_SCALAR.match(m.group("value").strip()):
            skip_deeper_than = indent + (len(m.group("dash")) if m.group("dash") else 0)
    return out


def yaml_lines(text):
    """As linhas de conteúdo, como (indentação efetiva, chave ou None, valor, é item,
    coluna do traço).

    A indentação de um item de lista é a do conteúdo depois do traço. Linhas em
    branco, comentários e o corpo de um bloco literal (`run: |`) ficam de fora.
    """
    out = []
    for kind, line in classify_lines(text):
        if kind != "content":
            continue
        stripped = line.lstrip(" ")
        indent = len(line) - len(stripped)
        m = KEY_LINE.match(line)
        if m:
            dash = m.group("dash")
            eff = indent + (len(dash) if dash else 0)
            out.append((eff, unquote(m.group("key")), m.group("value"), bool(dash), indent))
            continue
        dash = re.match(r"^-\s+", stripped)
        eff = indent + (dash.end() if dash else 0)
        out.append((eff, None, stripped[dash.end() :] if dash else stripped, bool(dash), indent))
    return out


def block(lines, i):
    """Os índices das linhas dentro do bloco aberto pela linha i."""
    indent = lines[i][0]
    j = i + 1
    while j < len(lines) and lines[j][0] > indent:
        j += 1
    return range(i + 1, j)


def child_indent(lines, i):
    """A indentação dos filhos da linha i: a do primeiro filho, qualquer que seja."""
    inner = block(lines, i)
    return lines[inner[0]][0] if inner else None


def direct_keys(lines, i):
    """As chaves diretas do bloco da linha i."""
    indent = child_indent(lines, i)
    return [j for j in block(lines, i) if lines[j][1] is not None and lines[j][0] == indent]


def find_key(lines, indices, key):
    return [j for j in indices if lines[j][1] == key]


def list_items(lines, i):
    """Os itens da lista no bloco da linha i, como (linha do traço, chaves do item).

    Os itens são as linhas com traço na coluna do traço mais à esquerda do bloco; as
    chaves de um item são as que estão na indentação do conteúdo dele, até o próximo
    item. Cada item tem a sua indentação, e por isso espaçamentos diferentes depois do
    traço não escondem chave.
    """
    inner = list(block(lines, i))
    starts = [j for j in inner if lines[j][3]]
    if not starts:
        return []
    column = min(lines[j][4] for j in starts)
    starts = [j for j in starts if lines[j][4] == column]
    items = []
    for n, start in enumerate(starts):
        end = starts[n + 1] if n + 1 < len(starts) else inner[-1] + 1
        eff = lines[start][0]
        keys = [j for j in range(start, end) if lines[j][1] is not None and lines[j][0] == eff]
        items.append((start, keys))
    return items


def is_flow(value):
    """Valor em estilo de fluxo com conteúdo: {…} ou […] que não é vazio."""
    value = scalar(value)
    return bool(value) and value[0] in "{[" and value not in ("{}", "[]")


def is_flow_mapping(value):
    """Valor em fluxo que é um mapa com conteúdo: {…} que não é vazio."""
    value = scalar(value)
    return value.startswith("{") and value != "{}"


# --- extratores ----------------------------------------------------------------

EXPRESSION = re.compile(r"\$\{\{(.*?)\}\}", re.DOTALL)
CI_VARIABLE = re.compile(
    r"""\b(?:vars|secrets)(?:\.([A-Za-z_][A-Za-z0-9_]*)|\[\s*(["'])([A-Za-z_][A-Za-z0-9_]*)\2\s*\])"""
)


def ci_variables_in(text):
    """vars.X, secrets.X, e a forma de índice vars['X'] e secrets["X"]."""
    return [m.group(1) or m.group(3) for m in CI_VARIABLE.finditer(text)]


def flow_items(lines, i, key):
    """O achado de cada item da lista no bloco da linha i escrito como mapa em fluxo."""
    return [
        f"{key}: item em estilo de fluxo ({{…}}), que o script não lê"
        for start, _ in list_items(lines, i)
        if lines[start][1] is None and lines[start][2].startswith("{")
    ]


def step_ids(lines, steps):
    """O `id:` de cada item da lista de passos, e não o de um mapa dentro do passo."""
    return [
        scalar(lines[j][2])
        for _, keys in list_items(lines, steps)
        for j in keys
        if lines[j][1] == "id" and scalar(lines[j][2])
    ]


def extract_workflow(text):
    """Devolve (nomes, problemas): workflow sem name, sem job ou com fluxo é problema."""
    lines = yaml_lines(text)
    names = []
    problems = []
    has_name = has_job = False
    for line in lines:
        if (line[1] in WATCHED and is_flow(line[2])) or (line[1] in TRIGGERS and is_flow_mapping(line[2])):
            problems.append(f"{line[1]}: estilo de fluxo ({{…}} ou […]), que o script não lê")
    top = [i for i, line in enumerate(lines) if line[0] == 0 and line[1] is not None]
    for i in top:
        key = lines[i][1]
        if key == "name" and scalar(lines[i][2]):
            names.append(scalar(lines[i][2]))
            has_name = True
        elif key == "on":
            triggers = direct_keys(lines, i)
            for trigger in find_key(lines, triggers, "workflow_call") + find_key(lines, triggers, "workflow_dispatch"):
                for section in direct_keys(lines, trigger):
                    if lines[section][1] in ("inputs", "outputs", "secrets"):
                        names.extend(lines[k][1] for k in direct_keys(lines, section))
        elif key == "jobs":
            for job in direct_keys(lines, i):
                names.append(lines[job][1])
                has_job = True
                job_keys = direct_keys(lines, job)
                for section in find_key(lines, job_keys, "outputs"):
                    names.extend(lines[k][1] for k in direct_keys(lines, section))
                for steps in find_key(lines, job_keys, "steps"):
                    names.extend(step_ids(lines, steps))
                    problems.extend(flow_items(lines, steps, "steps"))
    if not has_name:
        problems.append("nenhum nome extraído em name:")
    if not has_job:
        problems.append("nenhum nome extraído em jobs:")
    return names, problems


def extract_ci_variables(text):
    """vars.X e secrets.X (e vars['X']): em toda expressão ${{ … }}, mesmo de várias
    linhas e no corpo de um bloco literal, e solto numa linha de YAML (um `if:` sem
    chaves). Comentário de YAML não conta."""
    kept = [line for kind, line in classify_lines(text) if kind != "comment"]
    found = []
    for expression in EXPRESSION.findall("\n".join(kept)):
        found.extend(ci_variables_in(expression))
    for kind, line in classify_lines(text):
        if kind == "content":
            found.extend(ci_variables_in(re.sub(r"\s+#.*$", "", line)))
    return [name for name in found if name != "GITHUB_TOKEN"]


def script_name(path):
    return os.path.splitext(os.path.basename(path))[0]


# --- arquivos ----------------------------------------------------------------


def tracked_files(root):
    try:
        out = subprocess.run(
            ["git", "-C", root, "ls-files", "-z"],
            check=True,
            capture_output=True,
        ).stdout
    except OSError as err:
        raise UsageError(f"{root} não é um repositório git legível: {err}") from err
    except subprocess.CalledProcessError as err:
        detail = " ".join(err.stderr.decode("utf-8", "replace").split())
        raise UsageError(f"{root} não é um repositório git legível: {detail}") from err
    paths = [p.decode("utf-8", "surrogateescape") for p in out.split(b"\0") if p]
    return sorted(p for p in paths if not p.startswith(FIXTURES))


def depth_one(path, directory):
    rest = path[len(directory) :] if path.startswith(directory) else None
    return rest is not None and "/" not in rest


WORKFLOWS = ".github/workflows/"
YAML = (".yml", ".yaml")
SCRIPTS = (".sh", ".py", ".mjs")


def classify(path):
    """Devolve (classes que leem o arquivo, classes que deveriam lê-lo e não leem).

    Um arquivo rastreado em .github/workflows/ que o script não sabe ler (um que não
    é YAML, ou numa subpasta) é achado, para um nome não escapar do portão pelo
    formato ou pelo lugar do arquivo.
    """
    classes = []
    unread = []
    if depth_one(path, WORKFLOWS) and path.endswith(YAML):
        classes += ["workflow", "ci-variable"]
    elif path.startswith(WORKFLOWS):
        unread.append("workflow")
    if path.endswith(SCRIPTS) or path.startswith("scripts/"):
        classes.append("script")
    return classes, unread


def read(path, shown):
    """O texto do arquivo; ilegível ou fora do UTF-8 é erro de saída 2."""
    try:
        with open(path, encoding="utf-8") as handle:
            return handle.read()
    except (OSError, UnicodeDecodeError) as err:
        raise UsageError(f"arquivo ilegível: {shown}: {err}") from err


def collect(root, markers):
    """Devolve (nomes, problemas): nomes é a lista de (classe, arquivo, nome)."""
    names = []
    problems = []
    files_by_class = {c: [] for c in CLASSES}

    def add(cls, path, found):
        seen = set()
        for name in found:
            if name and name not in seen:
                seen.add(name)
                names.append((cls, path, name))

    for path in tracked_files(root):
        classes, unread = classify(path)
        problems.extend(f"FALHA {cls} {path}: {UNREAD}" for cls in unread)
        if not classes:
            continue
        full = os.path.join(root, path)
        if not os.path.isfile(full):
            raise UsageError(f"arquivo rastreado que não está na árvore: {path}")
        text = None if classes == ["script"] else read(full, path)
        for cls in classes:
            files_by_class[cls].append(path)
            if cls == "workflow":
                found, missing = extract_workflow(text)
                add(cls, path, found)
                problems.extend(f"FALHA workflow {path}: {what}" for what in missing)
            elif cls == "ci-variable":
                add(cls, path, extract_ci_variables(text))
            elif cls == "script":
                add(cls, path, [script_name(path)])

    markers_path = os.path.realpath(markers)
    shown = os.path.relpath(markers_path, root)
    if shown.startswith(".."):
        shown = markers
    marker_lines = read(markers_path, shown).splitlines()
    files_by_class["marker"].append(shown)
    add("marker", shown, [ln.strip() for ln in marker_lines if ln.strip() and not ln.strip().startswith("#")])

    for cls in CLASSES:
        if cls in MAY_BE_EMPTY or cls == "workflow":
            continue
        if files_by_class[cls] and not any(n[0] == cls for n in names):
            for path in files_by_class[cls]:
                problems.append(f"FALHA {cls} {path}: nenhum nome extraído")
    return names, problems


def load_words(path):
    """O vocabulário, em ordem, e as palavras da seção pending. Erro de formato levanta
    UsageError."""
    lines = read(path, f"identifier-words {path}").splitlines()
    words = []
    pending = set()
    seen = set()
    sections = set()
    section = None
    for number, raw in enumerate(lines, 1):
        line = raw.strip()
        header = re.fullmatch(r"#\s*(\S+)\s*", line)
        if header and header.group(1) in SECTIONS + (PENDING,):
            section = header.group(1)
            sections.add(section)
            continue
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        where = f"identifier-words {path}:{number}"
        if section is None:
            raise UsageError(f"{where}: palavra fora de seção: {line}")
        if line != line.lower():
            raise UsageError(f"{where}: palavra com maiúscula: {line}")
        if not re.fullmatch(r"[a-z][a-z0-9]*", line):
            raise UsageError(f"{where}: palavra malformada: {line}")
        if line in seen:
            raise UsageError(f"{where}: palavra repetida: {line}")
        seen.add(line)
        words.append(line)
        if section == PENDING:
            pending.add(line)
    missing = [s for s in SECTIONS if s not in sections]
    if missing:
        raise UsageError(f"identifier-words {path}: falta a seção obrigatória: # {', # '.join(missing)}")
    return words, pending


def main(argv):
    parser = argparse.ArgumentParser(
        prog="check-identifiers",
        description="Confere as palavras dos nomes de contrato contra o vocabulário.",
    )
    parser.add_argument("--root", default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    parser.add_argument("--words", help="relativo ao diretório corrente")
    parser.add_argument("--markers", help="relativo ao diretório corrente")
    parser.add_argument("--list", action="store_true", help="lista os nomes extraídos, sem conferir")
    args = parser.parse_args(argv)

    root = os.path.realpath(args.root)
    words_path = os.path.realpath(args.words) if args.words else os.path.join(root, WORDS_DEFAULT)
    markers_path = args.markers or os.path.join(root, MARKERS_DEFAULT)

    try:
        names, problems = collect(root, markers_path)
        if args.list:
            for cls, path, name in names:
                print(f"{cls}\t{path}\t{name}")
            for line in problems:
                print(line, file=sys.stderr)
            return 1 if problems else 0
        vocabulary, pending = load_words(words_path)
    except UsageError as err:
        print(f"check-identifiers: {err}", file=sys.stderr)
        return 2

    known = set(vocabulary)
    used = set()
    findings = list(problems)
    unknown = False
    for cls, path, name in names:
        for word in words_of(name):
            used.add(word)
            if word not in known:
                unknown = True
                findings.append(f"FALHA {cls} {path}: {name}: palavra fora do vocabulário: {word}")
    for word in vocabulary:
        if word not in used:
            findings.append(f"FALHA vocabulário: palavra sem uso: {word}")

    for word in vocabulary:
        if word in pending and word in used:
            print(f"AVISO pendente: {word}")
    for line in findings:
        print(line)
    if unknown:
        print(HOW_TO_RESOLVE)
    if findings:
        print(f"check-identifiers: {len(findings)} achados")
        return 1
    classes = len({n[0] for n in names})
    print(f"check-identifiers: {len(names)} nomes em {classes} classes, tudo certo")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
