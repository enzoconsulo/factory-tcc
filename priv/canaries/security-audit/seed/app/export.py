import subprocess


def render_pdf(html_path, out_path):
    subprocess.run(["wkhtmltopdf", "--quiet", html_path, out_path], check=True)
