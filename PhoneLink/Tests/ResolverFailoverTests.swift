import PhoneLink
import Testing

@Suite struct ResolverFailoverTests {
  @Test func triesResolversInOrderUntilOneAnswers() {
    let failover = ResolverFailover(["a", "b", "c"])
    var tried: [String] = []
    let answer: String? = failover.firstAnswer { resolver in
      tried.append(resolver)
      return resolver == "b" ? "answer" : nil
    }
    #expect(answer == "answer")
    #expect(tried == ["a", "b"])
  }

  @Test func startsWithTheLastResolverThatAnswered() {
    let failover = ResolverFailover(["a", "b", "c"])
    let _: String? = failover.firstAnswer { $0 == "b" ? $0 : nil }
    var tried: [String] = []
    let _: String? = failover.firstAnswer { resolver in
      tried.append(resolver)
      return resolver == "a" ? resolver : nil
    }
    #expect(tried == ["b", "c", "a"])
  }

  @Test func asksThePhoneFirstWhileConnectionsBypassIt() {
    // Connections fail, lookups through the phone work, and direct DNS is blocked.
    let failover = ResolverFailover(["a", "b"])
    let answer = failover.answer(isBypassing: true) { $0 } directly: { nil }
    #expect(answer == "a")
  }

  @Test func goesDirectAfterOneFailedResolverWhileConnectionsBypassThePhone() {
    let failover = ResolverFailover(["a", "b"])
    var tried: [String] = []
    let answer = failover.answer(isBypassing: true) { resolver -> String? in
      tried.append(resolver)
      return nil
    } directly: { "direct" }
    #expect(answer == "direct")
    #expect(tried == ["a"])
  }

  @Test func triesTheNextResolverOnARetryDuringABypass() {
    let failover = ResolverFailover(["a", "b"])
    let works: (String) -> String? = { $0 == "b" ? $0 : nil }
    #expect(failover.answer(isBypassing: true, viaPhone: works, directly: { nil }) == nil)
    #expect(failover.answer(isBypassing: true, viaPhone: works, directly: { nil }) == "b")
    #expect(failover.answer(isBypassing: true, viaPhone: works, directly: { nil }) == "b")
  }

  @Test func lookupsThatFailTogetherMoveOnOnlyOnce() {
    let failover = ResolverFailover(["a", "b", "c"])
    let fail: (String) -> String? = { _ in nil }
    _ = failover.answer(isBypassing: true) { resolver -> String? in
      // Another lookup starts with the same resolver and fails first.
      _ = failover.answer(isBypassing: true, viaPhone: fail, directly: { nil })
      return nil
    } directly: { nil }
    #expect(failover.answer(isBypassing: true, viaPhone: { $0 }, directly: { nil }) == "b")
  }

  @Test func neverGoesDirectOtherwise() {
    let failover = ResolverFailover(["a", "b"])
    var tried: [String] = []
    let answer = failover.answer(isBypassing: false) { resolver -> String? in
      tried.append(resolver)
      return nil
    } directly: { "direct" }
    #expect(answer == nil)
    #expect(tried == ["a", "b"])
  }

  @Test func keepsThePreferredResolverWhenNoneAnswer() {
    let failover = ResolverFailover(["a", "b"])
    let _: String? = failover.firstAnswer { $0 == "b" ? $0 : nil }
    let none: String? = failover.firstAnswer { _ in nil }
    #expect(none == nil)
    var tried: [String] = []
    let _: String? = failover.firstAnswer { resolver in
      tried.append(resolver)
      return resolver
    }
    #expect(tried == ["b"])
  }
}
