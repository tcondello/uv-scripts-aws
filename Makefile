# uv-scripts-aws: Makefile
#
# The recipes/ folder here is intentionally a duplicate of
# ../uv-scripts-colab/recipes/. They're the same files — the only difference
# between the two repos is the wrapper that launches them. `make sync-recipes`
# refreshes the copy and surfaces drift so we know when something changed
# upstream.

COLAB_REPO ?= ../uv-scripts-colab

.PHONY: sync-recipes diff-recipes help

help:
	@echo "Targets:"
	@echo "  sync-recipes   Copy recipes/*.py from \$$COLAB_REPO into recipes/"
	@echo "  diff-recipes   Show diff between this repo's recipes and \$$COLAB_REPO"
	@echo
	@echo "Override COLAB_REPO=<path> if the Colab repo lives elsewhere."

sync-recipes:
	@test -d $(COLAB_REPO)/recipes || { echo "error: $(COLAB_REPO)/recipes not found"; exit 1; }
	@cp $(COLAB_REPO)/recipes/*.py recipes/
	@echo "Synced recipes from $(COLAB_REPO)/recipes:"
	@ls -1 recipes/

diff-recipes:
	@diff -r $(COLAB_REPO)/recipes recipes/ && echo "(no drift)"
