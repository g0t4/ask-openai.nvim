# Python tests

Put new Python tests beside the module they cover and name them `<module>_test.py`.
Name test functions `test_<behavior>`. Use `<topic>_experiment.py` for exploratory scripts.
Use pytest's normal discovery for the default suite.

Put Lua tests next to their modules as `<module>_test.lua`. Run them with `make tests`.
Run live integration cases explicitly with `pytest -m integration`.
Use `<module>_test.ts` for TypeScript tests. Run web viewer tests with `npm test` from `tools/chat_viewer_web`.
