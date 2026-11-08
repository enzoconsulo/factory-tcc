from app import accounts

PASSWORD = "hunter2-test-password"
API_KEY = "sk_test_000000000000"


def test_username_rules():
    for bad in ("ab", "UPPER", "with space", "x" * 21):
        try:
            accounts.signup(bad, PASSWORD)
        except ValueError:
            continue
        raise AssertionError(bad)
