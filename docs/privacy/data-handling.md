# Data handling

Capture starts after the Mac user confirms participant consent and authorization. Local mode processes audio on the Mac. Cloud transcription streams selected audio to Deepgram. Model requests can include recent transcript and answers, relevant workspace text, and explicitly approved screenshots or OCR.

With no answer provider key, Delegaete generates answers on the Mac using MLX. The setup script downloads the model from Hugging Face. During generation, prompts stay on the Mac and the worker receives them through a private pipe. An enabled companion receives the resulting answers. Cloud transcription has its own settings and credentials.

Finished answers can include workspace citations. Paired browsers receive the cited file's relative name and page or section label alongside the answer. The session stores the original source labels and document digests on the Mac.

The Mac stores transcripts, answers and screenshots under its application support directory. Raw audio stays transient. Session deletion removes the app’s managed copies. Users can remove the independent workspace index through profile management. OS backups and copies already sent to providers follow their own retention settings. FileVault and backup configuration are managed in macOS.
