import pytest


@pytest.fixture(scope="session")
def shared_entries():
    return []
