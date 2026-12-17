"""Prints the poster for the cafe window. Offline script, not part of the server."""
from PIL import Image


def main():
    Image.open("assets/poster.png").resize((800, 1100)).save("poster-print.png")


if __name__ == "__main__":
    main()
