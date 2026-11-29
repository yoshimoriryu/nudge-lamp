APP_NAME := Nudge Lamp.app
VERSION := $(shell /usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Resources/Info.plist)

.PHONY: app test resources install uninstall run doctor release clean

app:
	./scripts/build-app.sh

test:
	swift test

# Runs the built app for a minute and fails if it is over its CPU or memory budget.
# See scripts/resource-check.sh for the budgets and how to change them.
resources: app
	./scripts/resource-check.sh

install:
	./install.sh --from-source

uninstall:
	./install.sh --uninstall

run: app
	-pkill -x NudgeLamp; while pgrep -x NudgeLamp >/dev/null; do sleep 0.2; done
	open "build/$(APP_NAME)"

# Launched through `open` so macOS reports the app's own permissions, not the terminal's.
# Without a terminal (CI, editors, agents) `tty` prints "not a tty", so write to a private
# temp file instead and print it, rather than creating a stray file named after that text.
doctor: app
	@if tty -s; then \
		open -n -W --stdout "$$(tty)" "build/$(APP_NAME)" --args --doctor; \
	else \
		out="$$(mktemp -t nudgelamp-doctor)" && \
		open -n -W --stdout "$$out" "build/$(APP_NAME)" --args --doctor; \
		status=$$?; cat "$$out"; rm -f "$$out"; exit $$status; \
	fi

# Builds a universal app, zips it, publishes it as a GitHub release for install.sh, and points
# the Homebrew cask in yoshimoriryu/homebrew-tap at it.
release: test resources
	UNIVERSAL=1 ./scripts/build-app.sh
	rm -f build/NudgeLamp.zip
	ditto -c -k --norsrc --noextattr --noacl --keepParent "build/$(APP_NAME)" build/NudgeLamp.zip
	gh release create "v$(VERSION)" build/NudgeLamp.zip \
		--title "Nudge Lamp $(VERSION)" \
		--generate-notes \
		--notes "Install or update with: curl -fsSL https://raw.githubusercontent.com/yoshimoriryu/nudge-lamp/main/install.sh | bash"
	./scripts/update-cask.sh "$(VERSION)" build/NudgeLamp.zip --publish

clean:
	rm -rf .build build
