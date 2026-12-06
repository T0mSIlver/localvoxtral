# Roadmap

Planned work on localvoxtral. Beyond this list, it gets bug fixes, not new
features.

## Planned

- [ ] Session joins for T3 Code, so dictating into it brings the session's
      context and learned terms, as a Claude Code join does
- [ ] Term biasing in every bundled speech model, not only Nemotron 3.5
      ([#2040](https://github.com/T0mSIlver/localvoxtral/pull/2040), waiting
      on the boost changes upstream in mlx-audio-swift)

## Not planned

- Session joins in more terminals (WezTerm, kitty and the others) or inside
  tmux and screen
- Git state from a remote host for remote sessions
- A documentation website beyond these docs
- Revisable transcripts, where the speech model rewrites text it already
  sent, and the non-streaming models that would need them (Qwen3-ASR,
  Granite Speech)
