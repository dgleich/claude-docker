# Environment

This is a Docker container with the following tools:

## Python
- Use `uv` for all Python tasks: installing packages, creating virtual environments, and running scripts.
- Do NOT use `pip`, `pip3`, or `python -m pip`. Use `uv pip` instead.
- To create a venv: `uv venv`
- To install packages: `uv pip install <package>` (inside a venv) or `uv tool install <package>` (for CLI tools)
- To run a script with dependencies: `uv run --with <package> script.py`
- To add dependencies to a project: `uv add <package>`

## Julia
- Julia is installed via juliaup. Use `julia` to start.
- To add packages: `julia -e 'using Pkg; Pkg.add("PackageName")'`
