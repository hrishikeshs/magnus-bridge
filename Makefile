EMACS ?= emacs

.PHONY: compile checkdoc test integration verify clean

compile:
	$(EMACS) -Q --batch -L . \
	  --eval '(setq load-prefer-newer t byte-compile-error-on-warn t)' \
	  -f batch-byte-compile magnus-bridge-mobile.el magnus-bridge-intents.el magnus-bridge.el

checkdoc:
	$(EMACS) -Q --batch -L . \
	  --eval '(progn (checkdoc-file "magnus-bridge-mobile.el") \
	                 (checkdoc-file "magnus-bridge-intents.el") \
	                 (checkdoc-file "magnus-bridge.el"))'

test:
	$(EMACS) -Q --batch -L . \
	  --eval '(setq load-prefer-newer t)' \
	  -l test/magnus-bridge-test.el \
	  -l test/magnus-bridge-mobile-test.el \
	  -l test/magnus-bridge-intents-test.el \
	  -f ert-run-tests-batch-and-exit

integration:
	./test/bridge-integration.sh

verify: compile checkdoc test

clean:
	rm -f *.elc
