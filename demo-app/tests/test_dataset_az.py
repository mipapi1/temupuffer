import pytest

from search import dataset


def test_az_uri_needs_an_account(monkeypatch):
    monkeypatch.delenv("AZURE_STORAGE_ACCOUNT_NAME", raising=False)
    monkeypatch.delenv("AZURE_STORAGE_ACCOUNT_URL", raising=False)
    with pytest.raises(ValueError, match="az://"):
        dataset.ChunkStore("az://temupuffer-search/embeddings")
