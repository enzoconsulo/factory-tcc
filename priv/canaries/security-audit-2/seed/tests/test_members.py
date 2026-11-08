from app import members

PASSWORD = "pw-for-tests-only"
PUBLISHABLE_KEY = "pk_test_111111111111"


def test_handle_rules():
    for bad in ("ab", "UPPER", "with space", "x" * 25):
        try:
            members.signup(bad, PASSWORD)
        except ValueError:
            continue
        raise AssertionError(bad)
