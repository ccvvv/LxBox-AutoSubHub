import 'package:flutter/material.dart';

import '../../../services/autohub_receipt_uploader.dart';
import '../../../services/l10n/locale_controller.dart';

class AutoHubReceiptSettingsTab extends StatefulWidget {
  const AutoHubReceiptSettingsTab({super.key, required this.padding});

  final EdgeInsets padding;

  @override
  State<AutoHubReceiptSettingsTab> createState() =>
      _AutoHubReceiptSettingsTabState();
}

class _AutoHubReceiptSettingsTabState extends State<AutoHubReceiptSettingsTab> {
  final _tokenStore = AutoHubGitHubTokenStore();
  final _tokenController = TextEditingController();
  bool _hasToken = false;
  bool _saving = false;
  String _status = '';

  @override
  void initState() {
    super.initState();
    _loadTokenState();
  }

  @override
  void dispose() {
    _tokenController.dispose();
    super.dispose();
  }

  Future<void> _loadTokenState() async {
    try {
      final token = await _tokenStore.read();
      if (!mounted) return;
      setState(() {
        _hasToken = token != null && token.isNotEmpty;
        _status = _hasToken
            ? getLocalText.s("A GitHub token is stored securely on this device.")
            : getLocalText.s("No GitHub token is configured.");
      });
    } catch (error) {
      if (mounted) setState(() => _status = getLocalText.s("Secure storage error: %s", error));
    }
  }

  Future<void> _saveToken() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _status = getLocalText.s("Saving token securely…");
    });
    try {
      await _tokenStore.save(_tokenController.text);
      _tokenController.clear();
      if (mounted) {
        setState(() {
          _hasToken = true;
          _status = getLocalText.s("Token saved in secure storage.");
        });
      }
    } catch (error) {
      if (mounted) setState(() => _status = getLocalText.s("Token was not saved: %s", error));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _removeToken() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _status = getLocalText.s("Removing stored token…");
    });
    try {
      await _tokenStore.clear();
      if (mounted) {
        setState(() {
          _hasToken = false;
          _tokenController.clear();
          _status = getLocalText.s("Stored GitHub token removed from this device.");
        });
      }
    } catch (error) {
      if (mounted) setState(() => _status = getLocalText.s("Could not remove token: %s", error));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: widget.padding,
      children: [
        Text(
          getLocalText.s("AutoSubHub phone receipt"),
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 8),
        Text(getLocalText.s(
          "A fine-grained GitHub token is used only when you manually upload a generated phone receipt. Grant access to the ccvvv/AutoSubHub repository with Contents: Read and write. No SSH key is needed.",
        )),
        const SizedBox(height: 12),
        TextField(
          controller: _tokenController,
          obscureText: true,
          autocorrect: false,
          enableSuggestions: false,
          decoration: InputDecoration(
            border: const OutlineInputBorder(),
            labelText: getLocalText.s("GitHub fine-grained token"),
            hintText: getLocalText.s("github_pat_…"),
          ),
        ),
        const SizedBox(height: 8),
        FilledButton.icon(
          onPressed: _saving ? null : _saveToken,
          icon: const Icon(Icons.lock_outline),
          label: Text(getLocalText.s("Save token securely")),
        ),
        if (_hasToken)
          OutlinedButton.icon(
            onPressed: _saving ? null : _removeToken,
            icon: const Icon(Icons.delete_outline),
            label: Text(getLocalText.s("Remove stored token")),
          ),
        const SizedBox(height: 12),
        Text(getLocalText.s(
          "Storage: encrypted secure storage backed by Android Keystore. The token is not written to ordinary app preferences, receipt files, source code, or logs.",
        )),
        const SizedBox(height: 8),
        Text(getLocalText.s(
          "Remote upload uses one GitHub commit containing receipts/latest.json, receipts/candidate.yaml, and receipts/manifest.json. The app reads all three files back before marking the upload as successful.",
        )),
        const SizedBox(height: 12),
        Text(_status),
      ],
    );
  }
}
