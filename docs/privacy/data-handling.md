# Data handling

Capture starts after the Mac user confirms participant consent and authorization. Local mode processes audio on the Mac. Cloud transcription streams selected audio to Deepgram. Model requests can include recent transcript and answers, relevant workspace text, and explicitly approved screenshots or OCR.

The Mac stores transcripts, answers and screenshots under its application support directory. Raw audio stays transient. Session deletion removes the app’s managed copies. Users can remove the independent workspace index through profile management. OS backups and copies already sent to providers follow their own retention settings. FileVault and backup configuration are managed in macOS.
