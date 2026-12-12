.DEFAULT_GOAL := build
ONLY ?=
export ONLY
.PHONY: build test ui-test help
build test ui-test:
	@bash scripts/make.sh $@
help:
	@printf '%s\n' 'make [build]    Build the Mac Catalyst app (unsigned Debug)' 'make test       All Catalyst unit tests (unsigned Debug)' 'make ui-test    Isolated Catalyst onboarding UI tests (signed DebugUI)' 'make ui-test ONLY=HomeClawUITests/OnboardingRegressionTests/testOneHomeSkipsSelection' 'DEVELOPER_DIR or XCODE_APP overrides .xcode-version.' 'UI signing: HOMECLAW_UI_SIGNING_IDENTITY (default Apple Development).' 'Logs and xcresults: build/make/; shared DerivedData: build/make/DerivedData.'
