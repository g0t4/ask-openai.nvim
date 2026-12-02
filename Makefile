
tags:
		ctags -R

TRASH := $(if $(filter Darwin,$(shell uname -s)),/opt/homebrew/bin/trash -F,trash)

redo_tags:
		wc -l tags && $(TRASH) tags && make tags && wc -l tags
		# show wordcount before and after for how much is added/removed since last build

.PHONY: tests
tests:
		fd --exclude experiments "_test\.lua$$" | xargs -I_ nvim --headless -c 'PlenaryBustedFile _'

clean:
		rm -f tags

