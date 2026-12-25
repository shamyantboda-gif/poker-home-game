# Poker Home Game

A phone-friendly web app for running the bank at a home poker game.

**Live:** https://poker-homegame.netlify.app · **Demo, no account:** https://poker-homegame.netlify.app/?demo

- The banker signs in, starts a game, and logs buy-ins and rebuys.
- Players open a link, pick their name, and enter their own payout by chip count or dollar total. No account needed.
- The app checks that payouts match buy-ins, then works out who pays whom in at most n - 1 payments.
- Finished games feed an all-time P&L for each player.

## How it works

One static page (`index.html`, plain JavaScript, no build step) talks to Supabase (Postgres and Auth).

- **Ledger:** every buy-in and payout is its own row, in integer cents. Totals are always calculated from the rows.
- **Bankers:** row level security limits each banker to their own players, games and settings.
- **Players:** they have no table access. They can only call three Postgres functions (`game_view`, `claim_seat`, `submit_payout`) using the game's random join code, so they can't change a buy-in. Payouts lock when the game ends.
- **Settling up:** the biggest loser pays the biggest winner until everyone is square.

## Run your own copy

1. Create a Supabase project and run `schema.sql` in the SQL Editor.
2. Put your project URL and publishable key at the top of `index.html`. That key is meant to be public. Never put the secret key there.
3. Host the folder anywhere static. `netlify.toml` is included for Netlify.
4. Sign-up works right away if **Confirm email** is off in Supabase's Email provider settings. To keep it on, connect an SMTP service.

If you host it somewhere else, change the `og:image` address in `index.html` too.
