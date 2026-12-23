# Configured mail withholding alternative

This standalone alternative keeps configured recipient resolution and the existing assessment and report gates. A healthy invocation with a configured recipient emits a fixed withholding warning and makes zero mail calls. Archive and latest publication remain available after validation. Ordinary jobs with no configured recipient proceed without a withholding warning.

Adopting this alternative would withhold previously working configured mail. It requires a separate decision. It is independent of the fresh-job opt-in candidate and has no activation or rollout.

The existing setup still requests optional Mail.Send on a future deployment when mail is configured. This alternative changes dispatch only. It neither removes existing access nor changes future consent behavior.
