.PHONY: help build test check release-local check-local check-local-models check-ui check-rust preview-package e2e render-tests e2e-dsh uitests

DERIVED_DATA ?= $(CURDIR)/.build/xcode
UITESTS_DERIVED_DATA ?= $(CURDIR)/.build/uitests
E2E_RENDER_OUTPUT ?= $(CURDIR)/.build/e2e-renders
PREVIEW_REF ?= HEAD
PREVIEW_OUTPUT ?= .build/preview
PREVIEW_ISOLATED_QA ?= 0

# Preserve CLI/environment values literally, including Make and shell syntax.
# Simple exported variables prevent a second Make expansion; the recipe is constant.
override PREVIEW_REF := $(value PREVIEW_REF)
override PREVIEW_OUTPUT := $(value PREVIEW_OUTPUT)
override PREVIEW_ISOLATED_QA := $(value PREVIEW_ISOLATED_QA)
export PREVIEW_REF PREVIEW_OUTPUT PREVIEW_ISOLATED_QA

help:
	@echo "make check       — сборка и Swift-тесты без настоящего ASR E2E"
	@echo "make build       — сборка macOS-приложения"
	@echo "make e2e         — все уровни (issue #105): make check + render-тесты (U-01/03/04/05/06)"
	@echo "                   + dsh mock-e2e + XCUITest E-01/03/04/06/09/11; сводка по уровням"
	@echo "make preview-package — build-only пакет PREVIEW_REF в PREVIEW_OUTPUT, без запуска app"
	@echo "  PREVIEW_ISOLATED_QA=1 — отдельный Golos Meet QA с пустыми data/settings/Keychain"
	@echo "make check-ui    — снимки рабочего окна и диктовки, сравнение с GOLOS_UI_BASELINE"
	@echo "make check-local — локальные тесты Swift и снимки интерфейса без XCUITest"
	@echo "make check-local-models — те же проверки с установленными моделями и синтетической речью"
	@echo "make release-local — сборка для этого Mac с двумя локальными движками распознавания"
	@echo "make check-rust  — юнит-тесты Rust-sidecar без модели"

build:
	xcodebuild build -scheme golos-meet -destination 'platform=macOS' -derivedDataPath "$(DERIVED_DATA)" CODE_SIGNING_ALLOWED=NO

test:
	@mkdir -p .build
	@set -eu; output=$$(mktemp -d "$$PWD/.build/memory.XXXXXX"); \
	  TEST_RUNNER_GOLOS_MEET_RENDER_MEMORY_PANEL="$$output" \
	  xcodebuild test $(XCODE_PACKAGE_FLAGS) -scheme golos-meet -destination 'platform=macOS' -derivedDataPath "$(DERIVED_DATA)" -only-testing:golos-meetTests -skip-testing:golos-meetTests/PipelineE2ETests CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual; \
	  xcrun swiftc -O Modules/review-ui.swift -o "$$output/review-ui"; \
	  python3 Scripts/verify-memory-ui.py "$$output/review-ui" "$$output"

check: test
	bash Scripts/check-agent.sh --all

.PHONY: check-agent evaluate-agent
check-agent:
	bash Scripts/check-agent.sh

evaluate-agent:
	bash Scripts/evaluate-agent.sh

check-ui:
	bash Modules/test-local.sh ui

check-local:
	DERIVED_DATA="$(DERIVED_DATA)" bash Modules/test-local.sh standard

check-local-models:
	DERIVED_DATA="$(DERIVED_DATA)" bash Modules/test-local.sh models

release-local:
	DERIVED_DATA="$(DERIVED_DATA)" bash Modules/package-local.sh release

check-rust:
	cd asr && cargo test --lib
	CARGO_TARGET_DIR="$(CURDIR)/.build/voice-asr" cargo test --locked --manifest-path Modules/VoiceASR/Cargo.toml

# E2E-прогон всех уровней (issue #105). Уровень 1 — make check (Swift-тесты).
# Уровень 2 — env-gated render-тесты (PNG в E2E_RENDER_OUTPUT) и dsh mock-e2e
# (мок OpenAI-совместимого LLM, без ключей и сети наружу). Уровень 3 —
# XCUITest E-сценарии над живым приложением в UI-test shell
# (GOLOS_MEET_UI_E2E=1 поверх GOLOS_MEET_TEST_MODE=1, изолированное хранилище).
e2e: check check-rust
	@set -e; \
	echo ""; \
	echo "== Уровень 1 (код, make check): PASSED =="; \
	"$(MAKE)" --no-print-directory render-tests; \
	echo "== Уровень 2 (render-тесты U-01/03/04/05/06): PASSED =="; \
	"$(MAKE)" --no-print-directory e2e-dsh; \
	echo "== Уровень 2/3 (dsh mock-e2e): PASSED =="; \
	"$(MAKE)" --no-print-directory uitests; \
	echo "== Уровень 3 (XCUITest E-01/03/04/06/09): PASSED =="; \
	echo ""; \
	echo "make e2e: сводка — уровень 1: pass; уровень 2: pass; уровень 3: pass"; \
	echo "render-отчёты: $(E2E_RENDER_OUTPUT)"

# Render-тесты уровня 2: рендеры пишутся в E2E_RENDER_OUTPUT, в конце
# проверяется, что PNG действительно созданы.
render-tests:
	@set -e; set -o pipefail; \
	mkdir -p "$(E2E_RENDER_OUTPUT)/agent-chat" "$(E2E_RENDER_OUTPUT)/documents" "$(E2E_RENDER_OUTPUT)/settings"; \
	env TEST_RUNNER_GOLOS_MEET_RENDER_AGENT_CHAT="$(E2E_RENDER_OUTPUT)/agent-chat" \
	  TEST_RUNNER_GOLOS_MEET_RENDER_UI_E2E="$(E2E_RENDER_OUTPUT)/documents" \
	  TEST_RUNNER_GOLOS_MEET_RENDER_TALK_SETTINGS=1 \
	  xcodebuild test $(XCODE_PACKAGE_FLAGS) -scheme golos-meet -destination 'platform=macOS' -derivedDataPath "$(DERIVED_DATA)" \
	  -only-testing:golos-meetTests/AgentChatTests \
	  -only-testing:golos-meetTests/AgentChatUIFlowTests \
	  -only-testing:golos-meetTests/DocumentsImportErrorRenderTests \
	  -only-testing:golos-meetTests/ThemePersistenceUITests \
	  -only-testing:golos-meetTests/TalkAutomaticRenderTests \
	  -only-testing:golos-meetTests/TalkConnectionRenderTests \
	  -only-testing:golos-meetTests/ProjectMemoryPanelTests \
	  2>&1 | tail -5; \
	files=$$(find "$(E2E_RENDER_OUTPUT)" -name '*.png' | wc -l | tr -d ' '); \
	echo "render PNG: $$files"; \
	[ "$$files" -ge 16 ] || { echo "FAIL: render-тесты не создали ожидаемые PNG"; exit 1; }

# dsh mock-e2e: локальный HTTP-сервер, реальные инструменты golos-qa и временный синтетический архив.
# Свежий worktree не содержит node_modules — ставятся по package-lock.json.
e2e-dsh:
	@cd research/dsh-spike-94 && if [ ! -d node_modules ]; then \
	  echo "dsh: ставлю node_modules по package-lock.json…"; \
	  npm ci --no-audit --no-fund --silent || { echo "FAIL: npm ci для dsh mock-e2e"; exit 1; }; fi
	@sh research/dsh-spike-94/test/e2e-mock.sh

# XCUITest E-сценарии: раннер UI-тестов на macOS должен быть подписан
# (CODE_SIGNING_ALLOWED=NO убивает раннер до установления AX-соединения).
# Отдельный идентификатор Debug не позволяет Xcode закрыть открытую рабочую копию.
uitests:
	@set -o pipefail; \
	xcodebuild test $(XCODE_PACKAGE_FLAGS) -scheme golos-meet -destination 'platform=macOS' -derivedDataPath "$(UITESTS_DERIVED_DATA)" \
	  -parallel-testing-enabled NO -only-testing:golos-meetUITests GOLOS_XCUI_SUFFIX=.ui-tests CODE_SIGN_IDENTITY="-" 2>&1 | tail -8

preview-package:
	python3 research/preview-package/package_preview.py

