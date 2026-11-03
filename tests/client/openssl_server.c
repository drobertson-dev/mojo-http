/* From mojo-native-http 820e37f (tests/outbound/openssl_server.c, Apache
 * License 2.0): the wire harness's OpenSSL server (tests/client/outbound_check.py
 * --openssl-server), unchanged below. MODE "update" asks for a KeyUpdate
 * before each response; "chacha" allows only ChaCha20-Poly1305. */
/* Independent libssl fixture; the Mojo client links only AWS-LC libcrypto. */
#include <openssl/ssl.h>
#include <openssl/err.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <unistd.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
int main(int argc, char **argv) {
    if (argc != 4) return 2;
    alarm(12);
    SSL_CTX *ctx=SSL_CTX_new(TLS_server_method());
    if (!ctx || !SSL_CTX_set_min_proto_version(ctx,TLS1_3_VERSION) ||
        SSL_CTX_use_certificate_chain_file(ctx,argv[1])!=1 ||
        SSL_CTX_use_PrivateKey_file(ctx,argv[2],SSL_FILETYPE_PEM)!=1) return 3;
    if (strcmp(argv[3],"chacha")==0 && !SSL_CTX_set_ciphersuites(ctx,"TLS_CHACHA20_POLY1305_SHA256")) return 4;
    int fd=socket(AF_INET,SOCK_STREAM,0);struct sockaddr_in a={0};a.sin_family=AF_INET;a.sin_addr.s_addr=htonl(INADDR_LOOPBACK);
    if (bind(fd,(struct sockaddr *)&a,sizeof(a)) || listen(fd,4)) return 5;
    socklen_t n=sizeof(a);if(getsockname(fd,(struct sockaddr *)&a,&n))return 6;
    printf("%d\n",ntohs(a.sin_port));fflush(stdout);
    int peer=accept(fd,NULL,NULL);SSL *ssl=SSL_new(ctx);SSL_set_fd(ssl,peer);
    if(SSL_accept(ssl)!=1){ERR_print_errors_fp(stderr);return 7;}
    for(int i=0;i<2;i++){
        char request[8192]={0};size_t used=0;
        while(!strstr(request,"\r\n\r\n")){
            int got=SSL_read(ssl,request+used,(int)(sizeof(request)-used-1));if(got<=0)return 8;used+=(size_t)got;
            if(used>=sizeof(request)-1)return 9;
        }
        if(strcmp(argv[3],"update")==0){
            if(SSL_key_update(ssl,SSL_KEY_UPDATE_REQUESTED)!=1 || SSL_do_handshake(ssl)!=1)return 10;
        }
        const char *response="HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello";
        if(SSL_write(ssl,response,(int)strlen(response))!=(int)strlen(response))return 11;
    }
    SSL_shutdown(ssl);SSL_free(ssl);close(peer);close(fd);SSL_CTX_free(ctx);return 0;
}
