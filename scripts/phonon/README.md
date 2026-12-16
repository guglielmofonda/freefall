# Hands-free commands on Apple silicon

This fork adds an opt-in microphone switch for local English speech recognition. Say **“Hey Freefall, open Notes”** in one utterance. Pause for about 0.8 seconds at the end. Use the wake phrase again for each new request.

## Set up the Mac app

Run the following from the root of your clone with the macOS Command Line Tools and [uv](https://docs.astral.sh/uv/) installed. The first command builds the app with its own local signing identity. The next two lines pin that public certificate fingerprint to this checkout.

```sh
make app-stable
fingerprint=$(security find-certificate -c 'Freefall Local Signing' -Z "$HOME/Library/Keychains/freefall-signing.keychain-db" | awk '/SHA-1 hash:/{print $3}')
test -n "$fingerprint" && git config --local freefall.signingIdentity "$fingerprint"
python3 scripts/phonon/install.py
curl --noproxy '*' -fsS http://127.0.0.1:8178/health
make open
```

Look for `FermionResearch/Phonon-2.5-English` and `"wake_word": "Hey Freefall"` in the health response. The installer uses a separate Python 3.12 environment. It downloads the model once and installs a per-user launch agent on 127.0.0.1 port 8178. It refuses to replace a different installation using the same launch agent name.

1. Open **Freefall → Settings → Privacy**. Review Screen Recording, Accessibility and Microphone. Drive also needs Input Monitoring. Reopen Freefall when prompted.
2. In **Settings → Voice**, leave the built-in speech model unselected and enable **Voice stays on this Mac**. Set the language to English.
3. Choose your planner and mode. For an initial check, use a harmless question such as **“Hey Freefall, what is two plus two?”**
4. In the menu bar, switch on **Hands-free**. **Ready** means the microphone is closed. **Listening** means it is open. Task status takes priority while Freefall works.
5. Switch it off or say **“Hey Freefall, stop listening.”** To also cancel an action, use the Stop control or press Esc twice within one second with Input Monitoring enabled.

The local certificate is specific to this Mac. After the first approval, ordinary builds in the pinned checkout reuse it. Keep the dedicated keychain and its password file private. The [local identity script](../../app/scripts/local-identity.sh) describes their locations and access. A missing or mismatched identity stops the build. Keep backup app bundles in compressed archives so macOS can find just one installed copy.

## What gets sent

While enabled, the app keeps the mic open and buffers speech in memory. It sends clips only to the loopback speech service. The service uses [Phonon 2.5 English](https://huggingface.co/FermionResearch/Phonon-2.5-English) to check the start of each utterance. Unmatched speech and a wake phrase alone return an empty command. Spoken replies pause during hands-free use.

The command after the phrase follows the typed request path, including the usual screen or app context, model, history and confirmation settings. Any nearby speaker or recording can trigger it. Switch off before private conversations. It starts off at launch and stops on lock, sleep, disconnection, or switching to push-to-talk.

Wait for the current task before making another request. A long pause ends a command. Clips over 24 seconds are discarded. The wake phrase can be missed or misheard. Use push-to-talk for longer requests.

## Personal vocabulary

Edit `~/Library/Application Support/Freefall/Phonon/Vocabulary.txt` outside the repository. The next utterance picks up changes. The installer preserves this file. See [the example](Vocabulary.example.txt).

- **Priority** supplies the first 25 hints. The wake phrase reserves two slots in hands-free mode. An alias after a vertical bar can correct an addressee in a supported Slack lookup or reply.
- **People** supplies extra hints for names. Check recipients before sending.
- **Apps** supports aliases after app cues such as “open”.
- **Work** supports aliases across apps. Choose distinctive terms.

## Optional Codex Fast launcher

Use **ChatGPT plan** in Settings → Models with a signed-in Codex CLI. Run the following to generate a private wrapper containing your local Codex path.

```sh
.venv/bin/python scripts/install_codex_fast.py
```

Copy the printed `codex_bin` setting into the top level of `~/.config/freefall/config.toml`, replacing any previous value. Use the model picker for a model your account supports. The launcher requests the Fast tier only for Freefall’s Codex app-server processes. Available tiers and usage depend on the account and model. Remove that setting and reopen Freefall to use the normal CLI defaults.

For terminal speech, the corresponding top-level configuration is

```toml
stt = "whisper-local:phonon-2.5-en"
stt_language = "en"
```

## Verification

These tests use generated input and simulated installation. They don't open the mic.

```sh
app/scripts/test.sh --filter 'HandsFreeTests|FreefallAppTests'
"$HOME/Library/Application Support/Freefall/Phonon/venv/bin/python" -B scripts/phonon/check_phonon.py
```

To stop the local service for the current login session, turn off Hands-free, then run `launchctl bootout "gui/$(id -u)/local.freefall.phonon"`. Rerunning the installer loads it again.
