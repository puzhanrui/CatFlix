import 'package:flutter/material.dart';

import '../../data/subscription_manager.dart';

/// 添加订阅页（Y01：三种模式——粘贴 JSON / 单个地址 / 订阅地址）。
class SubscriptionPage extends StatefulWidget {
  const SubscriptionPage({super.key, required this.manager});

  final SubscriptionManager manager;

  @override
  State<SubscriptionPage> createState() => _SubscriptionPageState();
}

class _SubscriptionPageState extends State<SubscriptionPage> {
  int _mode = 1; // 0=JSON 1=单个地址 2=订阅地址
  final TextEditingController _name = TextEditingController();
  final TextEditingController _address = TextEditingController();

  @override
  void dispose() {
    _name.dispose();
    _address.dispose();
    super.dispose();
  }

  void _submit() {
    final address = _address.text.trim();
    if (address.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请输入地址')),
      );
      return;
    }
    // JSON 模式：解析 {name,url} 数组，逐条添加（首版支持最简单的 list form）。
    if (_mode == 0 && address.startsWith('[')) {
      final added = _addFromJson(address);
      if (!mounted) return;
      Navigator.of(context).pop(added);
      return;
    }
    final ok = widget.manager.addEntry(
      name: _name.text.trim().isEmpty ? null : _name.text.trim(),
      address: address,
    );
    if (!mounted) return;
    if (!ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('该地址已存在')),
      );
      return;
    }
    Navigator.of(context).pop(true);
  }

  int _addFromJson(String raw) {
    // 轻量解析：形如 [{"name":"x","url":"..."}]；不引入额外依赖，用简单扫描。
    final urlPattern = RegExp(r'"url"\s*:\s*"([^"]+)"');
    final namePattern = RegExp(r'"name"\s*:\s*"([^"]+)"');
    final matches = urlPattern.allMatches(raw).toList();
    final names = namePattern.allMatches(raw).toList();
    var count = 0;
    for (var i = 0; i < matches.length; i++) {
      final url = matches[i].group(1) ?? '';
      final name = i < names.length ? names[i].group(1) : null;
      if (widget.manager.addEntry(name: name, address: url)) count++;
    }
    return count;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('添加订阅')),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ToggleButtons(
              isSelected: List.generate(3, (i) => i == _mode),
              onPressed: (i) => setState(() => _mode = i),
              children: const [
                Padding(padding: EdgeInsets.symmetric(horizontal: 12), child: Text('粘贴 JSON')),
                Padding(padding: EdgeInsets.symmetric(horizontal: 12), child: Text('单个地址')),
                Padding(padding: EdgeInsets.symmetric(horizontal: 12), child: Text('订阅地址')),
              ],
            ),
            const SizedBox(height: 20),
            if (_mode != 0)
              TextField(
                controller: _name,
                decoration: const InputDecoration(
                  labelText: '名称（留空自动派生）',
                  border: OutlineInputBorder(),
                ),
              ),
            if (_mode != 0) const SizedBox(height: 12),
            TextField(
              controller: _address,
              maxLines: _mode == 0 ? 6 : 1,
              decoration: InputDecoration(
                labelText: _mode == 0 ? 'JSON 内容' : (_mode == 1 ? '源地址（.md5 / index.js / .py）' : '订阅地址'),
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 20),
            FilledButton(onPressed: _submit, child: const Text('添加')),
          ],
        ),
      ),
    );
  }
}
