import 'package:flutter_test/flutter_test.dart';
import 'package:inkfetch/core/markdown_links.dart';

void main() {
  const base = (owner: 'Roambus', repo: 'inkfetch', branch: 'main');

  test('绝对 HTTP 链接保持原样，页内锚点转到当前 README 的 GitHub 章节', () {
    expect(
      resolveGitHubMarkdownUrl(
        reference: 'https://github.com/Roambus/inkfetch/issues',
        owner: base.owner,
        repo: base.repo,
        branch: base.branch,
      ),
      'https://github.com/Roambus/inkfetch/issues',
    );
    expect(
      resolveGitHubMarkdownUrl(
        reference: '#安装',
        owner: base.owner,
        repo: base.repo,
        branch: base.branch,
      ),
      'https://github.com/Roambus/inkfetch/blob/main/README.md#%E5%AE%89%E8%A3%85',
    );
  });

  test('相对 README 链接按所在目录规范化', () {
    expect(
      resolveGitHubMarkdownUrl(
        reference: 'guide.md',
        owner: base.owner,
        repo: base.repo,
        branch: base.branch,
        readmePath: 'docs/README.md',
      ),
      'https://github.com/Roambus/inkfetch/blob/main/docs/guide.md',
    );
    expect(
      resolveGitHubMarkdownUrl(
        reference: '../assets/icon.png',
        owner: base.owner,
        repo: base.repo,
        branch: base.branch,
        readmePath: 'docs/README.md',
        image: true,
      ),
      'https://raw.githubusercontent.com/Roambus/inkfetch/main/assets/icon.png',
    );
  });

  test('根相对图片走 raw，根相对页面走 blob', () {
    expect(
      resolveGitHubMarkdownUrl(
        reference: '/assets/icon.png',
        owner: base.owner,
        repo: base.repo,
        branch: base.branch,
        image: true,
      ),
      'https://raw.githubusercontent.com/Roambus/inkfetch/main/assets/icon.png',
    );
    expect(
      resolveGitHubMarkdownUrl(
        reference: '/LICENSE',
        owner: base.owner,
        repo: base.repo,
        branch: base.branch,
      ),
      'https://github.com/Roambus/inkfetch/blob/main/LICENSE',
    );
  });

  test('只允许 HTTP(S) 外链进入浏览器', () {
    expect(isSafeExternalHttpUrl('https://example.com/a'), isTrue);
    expect(isSafeExternalHttpUrl('http://localhost:8080'), isTrue);
    expect(isSafeExternalHttpUrl('javascript:alert(1)'), isFalse);
    expect(isSafeExternalHttpUrl('file:///C:/Windows'), isFalse);
  });

  test('图片候选地址包含 raw、代理与 CDN 回退', () {
    final urls = resolveGitHubMarkdownImageUrls(
      reference: './assets/icon.png?raw=true',
      owner: base.owner,
      repo: base.repo,
      branch: base.branch,
      readmePath: 'docs/README.md',
    );
    expect(
      urls.first,
      'https://raw.githubusercontent.com/Roambus/inkfetch/main/docs/assets/icon.png',
    );
    expect(
      urls,
      contains(
        'https://cdn.jsdelivr.net/gh/Roambus/inkfetch@main/docs/assets/icon.png',
      ),
    );
    expect(
      urls.any((url) => url.startsWith('https://gh-proxy.com/')),
      isTrue,
    );
    expect(
      urls,
      contains(
        'https://raw.gitmirror.com/Roambus/inkfetch/main/docs/assets/icon.png',
      ),
    );
  });

  test('GitHub 页面里的 blob/raw 图片地址也会转成 raw 候选', () {
    final urls = resolveGitHubMarkdownImageUrls(
      reference:
          'https://github.com/Roambus/inkfetch/blob/main/docs/shot.png?raw=true',
      owner: base.owner,
      repo: base.repo,
      branch: base.branch,
    );
    expect(
      urls.first,
      'https://raw.githubusercontent.com/Roambus/inkfetch/main/docs/shot.png',
    );
  });

  test('外部图床图片只保留原始地址', () {
    final urls = resolveGitHubMarkdownImageUrls(
      reference: 'https://img.shields.io/badge/build-passing-green',
      owner: base.owner,
      repo: base.repo,
      branch: base.branch,
    );
    expect(urls, ['https://img.shields.io/badge/build-passing-green']);
  });
}
