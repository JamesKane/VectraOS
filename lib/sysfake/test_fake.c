// SPDX-License-Identifier: BSD-2-Clause
// The wrappers over the fake: what a client and a server see of each other.
#include <rt/test.h>
#include <setjmp.h>
#include <sysfake/fake.h>

static struct vx_msg message(uint64_t tag, uint64_t word)
{
    return (struct vx_msg){.tag = tag, .words = 1, .word = {word}};
}

static void test_call_and_reply(void)
{
    vx_fake_reset();
    struct handle e, badge, pending;
    CHECK(vx_endpoint_create(&e) == VX_OK);
    CHECK(vx_badge_create(e, 77, &badge) == VX_OK);
    struct vx_msg request = message(1, 5), reply;
    CHECK(vx_call_start(badge, &request, 0, &pending) == VX_OK);
    CHECK(vx_call_result(pending, &reply) == VX_WOULD_BLOCK);

    VX_INCOMING(in);
    CHECK(vx_recv(e, &in, 1, 0) == VX_OK);
    CHECK(in.cookie == 77 && in.flags == VX_RECEIVED_BADGE && in.msg.word[0] == 5);
    struct vx_msg answer = message(0, 6);
    CHECK(vx_reply(&in.token, &answer) == VX_OK && !in.token.value);
    CHECK(vx_call_result(pending, &reply) == VX_OK && reply.word[0] == 6);
    CHECK(vx_call_result(pending, &reply) == VX_REVOKED);
    CHECK(vx_recv(e, &in, 1, 0) == VX_WOULD_BLOCK);

    CHECK(vx_close(&pending) == VX_OK && !pending.value);
    CHECK(vx_close(&badge) == VX_OK);
    CHECK(vx_recv(e, &in, 1, 0) == VX_OK);
    CHECK(in.msg.tag == VX_TAG_BADGE_GONE && in.cookie == 77 && !in.token.value);
    CHECK(vx_close(&e) == VX_OK);
    CHECK(vx_fake_handles() == 0);
}

static void test_tokens(void)
{
    vx_fake_reset();
    struct handle e, pending;
    CHECK(vx_endpoint_create(&e) == VX_OK);
    struct vx_msg request = message(1, 0), reply;
    VX_INCOMING(in);

    // Dropped: the caller is told.
    CHECK(vx_call_start(e, &request, 0, &pending) == VX_OK);
    CHECK(vx_recv(e, &in, 0, 0) == VX_OK);
    CHECK(vx_token_drop(&in.token) == VX_OK);
    CHECK(vx_call_result(pending, &reply) == VX_CANCELED);
    CHECK(vx_close(&pending) == VX_OK);

    // A reply that fails leaves the token; one too late consumes it.
    CHECK(vx_call_start(e, &request, 0, &pending) == VX_OK);
    CHECK(vx_recv(e, &in, 0, 0) == VX_OK);
    struct vx_msg bad = {.words = VX_MSG_WORDS + 1};
    CHECK(vx_reply(&in.token, &bad) == VX_INVALID && in.token.value);
    struct reply_token kept = vx_token_keep(&in.token);
    CHECK(vx_call_cancel(pending) == VX_OK);
    CHECK(vx_recv(e, &in, 0, 0) == VX_OK);
    CHECK(in.msg.tag == VX_TAG_CALL_GONE && in.token.value == kept.value);
    (void)vx_token_keep(&in.token); // a notice's token only names the call
    CHECK(vx_reply(&kept, &request) == VX_REVOKED && !kept.value);
    CHECK(vx_close(&pending) == VX_OK);
}

static void test_reply_recv_and_handles(void)
{
    vx_fake_reset();
    struct handle e, other, first, second;
    CHECK(vx_endpoint_create(&e) == VX_OK);
    CHECK(vx_endpoint_create(&other) == VX_OK);
    struct vx_msg request = {.tag = 1, .words = 1, .handles = 1, .word = {other.value}};
    CHECK(vx_call_start(e, &request, 0, &first) == VX_OK);
    VX_INCOMING(in);
    CHECK(vx_recv(e, &in, 0, 0) == VX_OK);
    // Copied: the sender keeps its own.
    CHECK(in.msg.word[0] && in.msg.word[0] != other.value);
    struct handle received = {in.msg.word[0]};
    CHECK(vx_close(&received) == VX_OK);

    request = message(2, 9);
    CHECK(vx_call_start(e, &request, 0, &second) == VX_OK);
    struct vx_msg answer = message(0, 1), reply;
    CHECK(vx_reply_recv(&in.token, &answer, e, &in, 1, 0) == VX_OK);
    CHECK(in.msg.word[0] == 9 && in.token.value);
    // The receive half fails after the reply went.
    CHECK(vx_reply_recv(&in.token, &answer, e, &in, 1, 0) == VX_WOULD_BLOCK && !in.token.value);
    CHECK(vx_call_result(first, &reply) == VX_OK);
    CHECK(vx_call_result(second, &reply) == VX_OK);
    CHECK(vx_close(&first) == VX_OK && vx_close(&second) == VX_OK);
    CHECK(vx_close(&e) == VX_OK && vx_close(&other) == VX_OK);
    CHECK(vx_fake_handles() == 0);
}

static void echo(void *ctx, struct handle endpoint)
{
    (void)ctx;
    VX_INCOMING(in);
    CHECK(vx_recv(endpoint, &in, 1, 0) == VX_OK);
    CHECK(vx_reply(&in.token, &in.msg) == VX_OK);
}

static void test_synchronous(void)
{
    vx_fake_reset();
    struct handle e;
    CHECK(vx_endpoint_create(&e) == VX_OK);
    struct vx_msg request = message(3, 4), reply = {};
    CHECK(vx_ipc_call(e, &request, &reply, 0, 0) == VX_TIMED_OUT);
    vx_fake_serve(e, echo, nullptr);
    CHECK(vx_ipc_call(e, &request, &reply, 0, 0) == VX_OK && reply.word[0] == 4);
    CHECK(vx_close(&e) == VX_OK);
    CHECK(vx_fake_handles() == 0);
}

static jmp_buf panicked;

static void jump(void)
{
    longjmp(panicked, 1);
}

// Debug builds catch a handler that loses a token.
static void test_lost_token(void)
{
#if VX_DEBUG
    vx_fake_reset();
    struct handle e, pending;
    CHECK(vx_endpoint_create(&e) == VX_OK);
    struct vx_msg request = message(1, 0);
    CHECK(vx_call_start(e, &request, 0, &pending) == VX_OK);
    static struct vx_incoming in;
    CHECK(vx_recv(e, &in, 0, 0) == VX_OK);
    vx_fake_on_panic(jump);
    if (!setjmp(panicked)) {
        (void)vx_recv(e, &in, 0, 0);
        CHECK(false);
    }
    vx_fake_on_panic(nullptr);
#endif
}

int main(void)
{
    test_call_and_reply();
    test_tokens();
    test_reply_recv_and_handles();
    test_synchronous();
    test_lost_token();
    return TEST_RESULT();
}
