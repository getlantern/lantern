import 'package:flutter_test/flutter_test.dart';
import 'package:lantern/core/widgets/app_webview.dart';

void main() {
  Object? result(String url, {bool allowLocalhost = true}) =>
      webViewCompletionResult(Uri.parse(url), allowLocalhost: allowLocalhost);

  test('purchase return URLs complete with their result', () {
    expect(result('https://lantern.io/?purchaseResult=true'), isTrue);
    expect(result('https://lantern.io/#/?purchaseResult=false'), isFalse);
  });

  test('Alipay success completes the checkout', () {
    expect(
      result('https://pay.example/return?trade_status=TRADE_SUCCESS'),
      isTrue,
    );
    expect(
      result('https://pay.example/return?trade_status=WAIT_BUYER_PAY'),
      isNull,
    );
  });

  test('OAuth callbacks complete with their query parameters', () {
    expect(result('lantern://auth?token=abc'), {'token': 'abc'});
    expect(result('https://lantern.io/auth?result=false'), {'result': 'false'});
    expect(result('lantern://auth'), isNull);
    expect(result('http://lantern.io/auth?token=abc'), isNull);
    expect(result('https://example.com/auth?token=abc'), isNull);
  });

  test('localhost completes only when allowed', () {
    expect(result('http://127.0.0.1:8080/done'), isTrue);
    expect(result('http://localhost:8080/done', allowLocalhost: false), isNull);
  });

  test('other pages are not completions', () {
    expect(result('https://checkout.stripe.com/pay/cs_123'), isNull);
  });
}
