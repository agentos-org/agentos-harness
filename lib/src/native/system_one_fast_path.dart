/// Returns whether [goal] is a short conversational turn that does not need
/// either complexity classification or tool routing.
bool isLightweightConversation(String goal) {
  final normalized = goal.toLowerCase().replaceAll(
    RegExp(r'[\s.,!?;:，。！？；：、~～…\-—_]+'),
    '',
  );
  const intents = <String>{
    'hi',
    'hello',
    'hey',
    'hiya',
    'goodmorning',
    'goodafternoon',
    'goodevening',
    '你好',
    '您好',
    '嗨',
    '哈喽',
    '早上好',
    '早安',
    '晚上好',
    '晚安',
    'thanks',
    'thankyou',
    'thx',
    '谢谢',
    '感谢',
    'ok',
    'okay',
    '好的',
    '明白',
    '收到',
    'bye',
    'goodbye',
    '再见',
    '拜拜',
  };
  return intents.contains(normalized);
}
