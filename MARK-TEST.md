# Mark Vision - personal proof of concept
Based on VisionClaude (original license retained). Separate from BookedOnMute and the existing Mark project.

## Status
Gateway behavior has been tested with a mocked upstream. No physical iOS build, Apple signing, live API response, or glasses hardware test has been verified.

## Build
Use the manually dispatched workflow at .github/workflows/mark-ios.yml with the authorized public GitHub repository and standard free macOS runner. It uses a macOS runner and produces an unsigned device IPA. The build also runs on changes to the iOS source or workflow on main. Never add secrets to the public source or logs. Never upload API keys or local gateway credentials. The source pins the original 0.5.0 Meta SDK and uses a separate app identity and Meta Developer Mode rather than the original developer's credentials. Compatibility remains unverified. On a Mac, the project may also be opened in Xcode.

## Run
Run Start-Mark-Vision.ps1 locally and approve key-file use. The key is not part of the IPA. Use PC-only mode first. The gateway uses GPT-6.1 Terra through the Responses API, limits each output to 500 tokens and allows up to 60 requests per hour (not a dollar budget). Conversation context is limited to eight turns and 30 minutes; images are discarded after the turn.

For trusted private home Wi-Fi testing, enter the laptop IP, port 18790 and gateway token in the app. Do not share the token. LAN traffic is HTTP; do not transmit sensitive data, use a public network, or expose the port to the Internet. Do not disable the firewall. The Windows network was previously classified Public; resolve that before LAN testing.

## Hardware checks
1. Sign and install the IPA, using an authorized personal Apple account. Enable iOS Developer Mode if needed.
2. Grant local network, camera, microphone and speech permissions as appropriate.
3. Test a non-sensitive text request and confirm a real OpenAI response.
4. Select Meta Ray-Ban, authorize registration and camera access, verify the live preview and fresh frames.
5. Ask a visual question about a non-sensitive test object and confirm audio output routes through the glasses.
6. Test locked-screen/background behavior separately.

Rollback: original upstream commit a6e9cc3 remains preserved. Existing Mark and BookedOnMute projects are untouched.
