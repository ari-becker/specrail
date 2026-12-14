"""Starting the server as each editor starts it: the encoding it settles on,
the project it serves, and the file watching it asks for."""

import pytest
from lsprotocol import types

import support
from conftest import EDITORS, EditorClient


# specrail: verifies specs/lsp.spec.md § 1.1 Transport
async def test_the_server_answers_on_stdio_for_the_project_at_the_workspace_root(
    client: EditorClient,
):
    # The client started `specrail lsp`, and initialized it in JSON-RPC over
    # its stdin and stdout, with the project as the workspace root.
    client.open("src/t.py")
    found = await client.text_document_definition_async(
        types.DefinitionParams(**client.at("src/t.py", "Password"))
    )
    # The server found the project there, as the CLI run there would.
    heading = found[0] if isinstance(found, list) else found
    assert isinstance(heading, types.Location)
    assert support.path_of(client.root, heading.uri) == "specs/a.spec.md"
    assert support.specrail(client.root, "check").returncode == 0
    assert client.messages == []


# specrail: verifies specs/lsp.spec.md § 1.4 Position encoding
async def test_the_encoding_is_the_one_the_editor_can_count(client: EditorClient):
    utf8, utf16 = types.PositionEncodingKind.Utf8, types.PositionEncodingKind.Utf16
    general = client.capabilities.general if client.capabilities else None
    offered = (general.position_encodings if general else None) or []
    assert client.encoding == (utf8 if utf8 in offered else utf16)
    assert client.encoding == EDITORS[client.editor]
    # The heading "## § 1.2 Café 🔑" ends at column 20 in UTF-8, where § and
    # é take two bytes each and 🔑 four, and at 16 in UTF-16, where 🔑 takes
    # two code units and § one.
    client.open("src/t.py")
    found = await client.text_document_definition_async(
        types.DefinitionParams(**client.at("src/t.py", "Café"))
    )
    heading = found[0] if isinstance(found, list) else found
    assert isinstance(heading, types.Location)
    assert heading.range.end.character == (20 if client.encoding == utf8 else 16)


# specrail: verifies specs/lsp.spec.md § 1.2 Live index
async def test_files_are_watched_where_the_editor_lets_servers_ask(client: EditorClient):
    capabilities = client.capabilities
    assert capabilities is not None
    watched = capabilities.workspace and capabilities.workspace.did_change_watched_files
    if not (watched and watched.dynamic_registration):
        # Registering a capability the client cannot take would break the
        # protocol, so the editor reports only saves.
        await client.settle()
        assert client.registrations == []
        return
    await client.settle()
    methods = [r.method for r in client.registrations]
    assert methods == [types.WORKSPACE_DID_CHANGE_WATCHED_FILES]
    # A section retitled on disk makes the open test file's reference stale.
    client.open("src/t.py")
    a = support.read(client.root, "specs/a.spec.md").replace("§ 1.1 Password", "§ 1.1 Passphrase")
    support.write(client.root, {"specs/a.spec.md": a})
    change = types.FileEvent(
        uri=support.uri(client.root, "specs/a.spec.md"), type=types.FileChangeType.Changed
    )
    client.workspace_did_change_watched_files(types.DidChangeWatchedFilesParams(changes=[change]))
    await client.settle()
    diagnostics = client.diagnostics[support.uri(client.root, "src/t.py")]
    assert ["stale reference" in d.message for d in diagnostics] == [True]


# specrail: verifies specs/lsp.spec.md § 1.2 Live index
async def test_a_saved_file_is_read_again(client: EditorClient):
    client.open("src/t.py")
    a = support.read(client.root, "specs/a.spec.md").replace("§ 1.1 Password", "§ 1.1 Passphrase")
    support.write(client.root, {"specs/a.spec.md": a})
    saved = types.DidSaveTextDocumentParams(text_document=client.doc("specs/a.spec.md"))
    client.text_document_did_save(saved)
    await client.settle()
    diagnostics = client.diagnostics[support.uri(client.root, "src/t.py")]
    assert ["stale reference" in d.message for d in diagnostics] == [True]


# specrail: verifies specs/lsp.spec.md § 1.5 Without a project
@pytest.mark.files({"specrail.toml": None})
async def test_without_a_project_the_server_says_why_once_and_answers_empty(client: EditorClient):
    client.open("src/t.py")
    found = await client.text_document_definition_async(
        types.DefinitionParams(**client.at("src/t.py", "§ 1.2"))
    )
    assert found is None
    assert len(client.messages) == 1
    assert client.messages[0].type == types.MessageType.Warning
