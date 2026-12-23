// SPDX-License-Identifier: Apache-2.0

bool validPanelPublicPort(int port) => port > 0 && port <= 65535 && port != 80;
