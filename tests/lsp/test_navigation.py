"""Moving between specs and tests: definition, references, hover and
completion, with every position counted in the encoding the editor settled
on."""

import pytest
from lsprotocol import types

import support
from conftest import EditorClient

KEY = "## § 1.2 Café 🔑"


def location(found) -> types.Location:
    """The one location a definition request found."""
    if isinstance(found, list):
        assert len(found) == 1
        found = found[0]
    assert isinstance(found, types.Location)
    return found


# specrail: verifies specs/lsp.spec.md § 2.1 Reference to section
async def test_a_reference_line_leads_to_its_heading(client: EditorClient):
    client.open("src/t.py")
    found = await client.text_document_definition_async(
        types.DefinitionParams(**client.at("src/t.py", "Café"))
    )
    heading = location(found)
    assert support.path_of(client.root, heading.uri) == "specs/a.spec.md"
    a = support.read(client.root, "specs/a.spec.md")
    assert heading.range.start == support.position(a, KEY, client.encoding)
    assert heading.range.end == support.line_end(a, KEY, client.encoding)


# specrail: verifies specs/lsp.spec.md § 2.1 Reference to section
async def test_a_dependency_entry_leads_to_its_heading(client: EditorClient):
    client.open("specs/b.spec.md")
    found = await client.text_document_definition_async(
        types.DefinitionParams(**client.at("specs/b.spec.md", "🔑"))
    )
    heading = location(found)
    a = support.read(client.root, "specs/a.spec.md")
    assert support.path_of(client.root, heading.uri) == "specs/a.spec.md"
    assert heading.range.start == support.position(a, KEY, client.encoding)


# specrail: verifies specs/lsp.spec.md § 2.1 Reference to section
@pytest.mark.files(support.CITATIONS)
@pytest.mark.parametrize("path", ["specs/c.spec.md", "src/c.py"], ids=["in a spec", "in code"])
async def test_a_citation_leads_to_its_heading(client: EditorClient, path: str):
    client.open(path)
    found = await client.text_document_definition_async(
        types.DefinitionParams(**client.at(path, "Café"))
    )
    heading = location(found)
    assert support.path_of(client.root, heading.uri) == "specs/a.spec.md"
    a = support.read(client.root, "specs/a.spec.md")
    assert heading.range.start == support.position(a, KEY, client.encoding)


# specrail: verifies specs/lsp.spec.md § 2.2 Section to references
@pytest.mark.files(support.CITATIONS)
async def test_a_heading_leads_to_its_citations(client: EditorClient):
    client.open("specs/a.spec.md")
    context = types.ReferenceContext(include_declaration=False)
    found = await client.text_document_references_async(
        types.ReferenceParams(**client.at("specs/a.spec.md", "Login"), context=context)
    )
    c_spec = support.read(client.root, "specs/c.spec.md")
    c_py = support.read(client.root, "src/c.py")
    # A citation is found from its marker, to the end of its line.
    cited = [
        ("specs/c.spec.md", f"{support.MARKER} see specs/a.spec.md § 1.2", c_spec),
        ("specs/c.spec.md", f"{support.MARKER} see specs/a.spec.md § 1 Login", c_spec),
        ("src/c.py", f"{support.MARKER} see", c_py),
    ]
    wanted = [
        (
            path,
            support.position(text, needle, client.encoding),
            support.line_end(text, needle, client.encoding),
        )
        for path, needle, text in cited
    ]
    got = [(support.path_of(client.root, r.uri), r.range.start, r.range.end) for r in found or []]
    # The three citations, with the two references and the dependency entry.
    assert len(got) == 6
    assert all(w in got for w in wanted)


PASSWORD_CITED = {"src/d.py": f"# {support.MARKER} see specs/a.spec.md § 1.1 Password\n"}


# specrail: verifies specs/lsp.spec.md § 2.3 Hover
@pytest.mark.files({**support.CITATIONS, **PASSWORD_CITED})
async def test_a_citation_shows_its_section(client: EditorClient):
    # § 1.2 Café 🔑, cited in a spec's context, has no metadata block.
    client.open("specs/c.spec.md")
    hovered = await client.text_document_hover_async(
        types.HoverParams(**client.at("specs/c.spec.md", "Café"))
    )
    assert hovered is not None
    assert isinstance(hovered.contents, types.MarkupContent)
    assert hovered.contents.value == "## § 1.2 Café 🔑\n\nIt MUST accept a key."
    # § 1.1 Password, cited in code, has one.
    client.open("src/d.py")
    hovered = await client.text_document_hover_async(
        types.HoverParams(**client.at("src/d.py", "Password"))
    )
    assert hovered is not None
    assert isinstance(hovered.contents, types.MarkupContent)
    assert (
        hovered.contents.value
        == '## § 1.1 Password\n```toml\nx-owner = "auth"\n```\n\nIt MUST accept a password.'
    )


# specrail: verifies specs/lsp.spec.md § 2.2 Section to references
async def test_a_heading_leads_to_everything_naming_its_subtree(client: EditorClient):
    client.open("specs/a.spec.md")
    context = types.ReferenceContext(include_declaration=False)
    found = await client.text_document_references_async(
        types.ReferenceParams(**client.at("specs/a.spec.md", "Login"), context=context)
    )
    t = support.read(client.root, "src/t.py")
    b = support.read(client.root, "specs/b.spec.md")
    # A reference line is found from its marker, and a dependency entry from
    # its opening quote, each to the end of its line.
    marker = f"{support.MARKER} verifies "
    expected = [
        ("specs/b.spec.md", '"specs/a.spec.md § 1.2 Café 🔑",', b),
        ("src/t.py", marker + support.REFERENCES[0], t),
        ("src/t.py", marker + support.REFERENCES[1], t),
    ]
    wanted = [
        (
            path,
            support.position(text, needle, client.encoding),
            support.line_end(text, needle, client.encoding),
        )
        for path, needle, text in expected
    ]
    got = [(support.path_of(client.root, r.uri), r.range.start, r.range.end) for r in found or []]
    assert sorted(got, key=lambda found: (found[0], found[1].line)) == wanted


# specrail: verifies specs/lsp.spec.md § 2.3 Hover
async def test_hover_shows_the_named_section(client: EditorClient):
    client.open("src/t.py")
    found = await client.text_document_hover_async(
        types.HoverParams(**client.at("src/t.py", "Password"))
    )
    assert found is not None
    assert isinstance(found.contents, types.MarkupContent)
    assert found.contents.kind == types.MarkupKind.Markdown
    assert (
        found.contents.value
        == '## § 1.1 Password\n```toml\nx-owner = "auth"\n```\n\nIt MUST accept a password.'
    )


def edit_of(item: types.CompletionItem) -> types.TextEdit:
    assert isinstance(item.text_edit, types.TextEdit)
    return item.text_edit


# specrail: verifies specs/lsp.spec.md § 2.4 Completion
async def test_completion_offers_paths_then_headings(client: EditorClient):
    typed = f"# {support.MARKER} verifies specs/a"
    client.open("src/t.py")
    client.change("src/t.py", typed + "\n")
    found = await client.text_document_completion_async(
        types.CompletionParams(**client.at("src/t.py", typed, after=True))
    )
    items = found.items if isinstance(found, types.CompletionList) else found or []
    assert sorted(i.label for i in items) == ["specs/a.spec.md", "specs/b.spec.md"]
    # The editor filters by what was typed, and the edit replaces it.
    path = next(i for i in items if i.label == "specs/a.spec.md")
    assert (
        support.apply(typed, [edit_of(path)], client.encoding)
        == f"# {support.MARKER} verifies specs/a.spec.md"
    )

    typed = f"# {support.MARKER} verifies specs/a.spec.md § 1.2 Ca"
    client.change("src/t.py", typed + "\n")
    found = await client.text_document_completion_async(
        types.CompletionParams(**client.at("src/t.py", typed, after=True))
    )
    items = found.items if isinstance(found, types.CompletionList) else found or []
    labels = [i.label for i in items]
    assert labels == ["§ 1 Login", "§ 1.1 Password", "§ 1.2 Café 🔑"]
    key = items[2]
    expected = f"# {support.MARKER} verifies specs/a.spec.md § 1.2 Café 🔑"
    assert support.apply(typed, [edit_of(key)], client.encoding) == expected


# specrail: verifies specs/lsp.spec.md § 2.4 Completion
async def test_completion_offers_the_words_after_the_marker(client: EditorClient):
    typed = f"# {support.MARKER} "
    client.open("src/t.py")
    client.change("src/t.py", typed + "\n")
    found = await client.text_document_completion_async(
        types.CompletionParams(**client.at("src/t.py", typed, after=True))
    )
    items = found.items if isinstance(found, types.CompletionList) else found or []
    assert sorted(i.label for i in items) == ["see", "verifies"]
    verifies = next(i for i in items if i.label == "verifies")
    expected = f"# {support.MARKER} verifies "
    assert support.apply(typed, [edit_of(verifies)], client.encoding) == expected

    # A spec file reads only citations, so it is offered only `see`.
    a = f"Context.\n{support.MARKER} \n\n---\n\n" + support.A_SPEC
    client.open("specs/a.spec.md", a)
    found = await client.text_document_completion_async(
        types.CompletionParams(**client.at("specs/a.spec.md", f"{support.MARKER} ", after=True))
    )
    items = found.items if isinstance(found, types.CompletionList) else found or []
    assert [i.label for i in items] == ["see"]


# specrail: verifies specs/lsp.spec.md § 2.4 Completion
async def test_completion_in_a_dependency_entry_writes_the_section_sign(client: EditorClient):
    typed = '  "specs/a.spec.md % 1.1'
    b = support.read(client.root, "specs/b.spec.md").replace(
        '  "specs/a.spec.md § 1.2 Café 🔑', typed
    )
    client.open("specs/b.spec.md", b)
    found = await client.text_document_completion_async(
        types.CompletionParams(**client.at("specs/b.spec.md", typed, after=True))
    )
    items = found.items if isinstance(found, types.CompletionList) else found or []
    password = next(i for i in items if i.label == "§ 1.1 Password")
    completed = b.replace(typed, '  "specs/a.spec.md § 1.1 Password')
    assert support.apply(b, [edit_of(password)], client.encoding) == completed
