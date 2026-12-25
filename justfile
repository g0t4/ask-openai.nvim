set default-list
set positional-arguments

# Run Python, Lua and web viewer tests
test: test-python test-lua test-web

# Run the default Python suite or pass a pytest selection
test-python *args:
    .venv/bin/python -m pytest "$@"

# Run Plenary tests, excluding archived experiments
test-lua:
    make tests

# Run the web viewer TypeScript tests
test-web:
    npm --prefix tools/chat_viewer_web test

# Start the web viewer dev server
dev:
    npm --prefix tools/chat_viewer_web run dev

# Build the web viewer
build:
    npm --prefix tools/chat_viewer_web run build

# Run the separate RAG tests
test-rag:
    cd lua/ask-openai/rag && just test

# Run Python integration tests against the live server
test-live *args:
    .venv/bin/python -m pytest -m integration "$@"
